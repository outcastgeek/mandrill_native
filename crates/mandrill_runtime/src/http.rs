//! Thin C-ABI export of `crates/effect_server` (`server!`, `router!`, `route!`, `endpoint!`,
//! `reply!`, `stream!`, `HttpProtocols::Http1And2`, and RFC 6455 `WebSockets`).
//!
//! Live TCP/H2C/WS listeners AND zero-port synthetic requests execute through the SAME
//! `effect_server` route table, `before_routing` / `after_response` pipeline, and linear
//! one-shot `ClResponse` settlement handle.

use crate::abi::{
    MANDRILL_RESPONSE_FLAG_SSE, MANDRILL_RESPONSE_FLAG_STREAM,
    MANDRILL_RESPONSE_FLAG_WS_CUSTOM_PING, MANDRILL_ROUTE_FLAG_TRAVERSE,
    MANDRILL_ROUTE_FLAG_WEBSOCKET, MandrillEvent, MandrillEventKind, MandrillHeaderPair,
    MandrillHttpRequestHead, MandrillPipelinePhase, MandrillStatus,
};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::http_helpers::{encode_url_part, format_url, string_scalar};
use crate::memory::REGION_SERVER;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use effect::memory::{Bytes as MemBytes, MemoryError, MetadataLock, PreparedMemory, RunFrames};
use effect::{
    Cancellation, Effect, EffectEnvironment, Exit, PanicMessageOverflow, PreparedCleanupConfig,
    PreparedCleanupPool, PreparedPanicConfig, PreparedPanicPool, effect, effect_future,
    effect_scope, effect_sync, effect_try_future, effect_try_sync,
};
use effect_server::native::axum::body::{Body, to_bytes};
use effect_server::native::axum::extract::FromRequestParts;
use effect_server::native::axum::extract::ws::{CloseFrame, Message, Utf8Bytes, WebSocket, WebSocketUpgrade};
use effect_server::native::axum::response::IntoResponse;
use effect_server::native::bytes::Bytes;
use effect_server::native::http::header::{CONTENT_TYPE, HeaderName, HeaderValue, SEC_WEBSOCKET_KEY, UPGRADE};
use effect_server::native::http::{self, HeaderMap, Method, StatusCode};
use effect_server::native::tower::{Layer, Service};
use effect_server::partition_demand::{
    frame_pool_demand, layout_envelope, prepared_cleanup_pool_demand, prepared_panic_pool_demand,
    run_frames_demand,
};
use effect_server::{
    BodyPolicy, HasTokio, HostPolicy, HttpMethodSet, HttpProtocols, PreparedHostCapacity,
    PreparedRequestControlCapacity, PreparedServer, Request, Route, Router, RoutingRequest,
    ServerError, ServerHost, endpoint, reply, route, router, server, stream,
};
use effect_tokio::TokioTasks;
use std::alloc::Layout;
use std::collections::BTreeMap;
use std::convert::Infallible;
use std::future::Future;
use std::net::SocketAddr;
use std::num::NonZeroUsize;
use std::pin::Pin;
use std::str::FromStr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot};

/// Default HTTP request body cap when `WebRequestHooks` has not been configured.
const DEFAULT_HTTP_MAX_BODY_BYTES: usize = 16 * 1024 * 1024;

/// Hook callback installed by Step 4 (`web.rs`) so `effect_server` applies `effect_server_web`
/// CSP nonces, locale negotiation, body limits, and security response headers without circular dependencies.
pub trait WebRequestHooks: Send + Sync + 'static {
    /// Produce `(csp_nonce, locale_tag)` for an incoming request's headers.
    fn prepare_request(&self, headers: &HeaderMap) -> (String, String);
    /// Apply `effect_server_web::Security` headers onto an outgoing `http::Response<Body>`.
    fn apply_response_headers(&self, nonce: &str, response: &mut http::Response<Body>);
    /// Configured maximum request body bytes (from `MandrillWebSecurityConfig::max_body_bytes`).
    fn max_body_bytes(&self) -> usize;
}

/// Extension carrying an extracted `WebSocketUpgrade` and its `101 Switching Protocols` handoff slot.
#[derive(Clone)]
struct WsUpgradeSlot {
    upgrade: Arc<MetadataLock<Option<WebSocketUpgrade>>>,
    response: Arc<MetadataLock<Option<http::Response<Body>>>>,
}

impl WsUpgradeSlot {
    fn new(upgrade: WebSocketUpgrade) -> Self {
        Self {
            upgrade: Arc::new(MetadataLock::new(Some(upgrade))),
            response: Arc::new(MetadataLock::new(None)),
        }
    }

    fn take_upgrade(&self) -> Option<WebSocketUpgrade> {
        self.upgrade.with(Option::take)
    }

    fn install_response(&self, resp: http::Response<Body>) {
        self.response.with(|slot| {
            *slot = Some(resp);
        });
    }

    fn take_response(&self) -> Option<http::Response<Body>> {
        self.response.with(Option::take)
    }
}

/// Extension carrying request-scoped `(csp_nonce, locale_tag, trace_hi, trace_lo, trace_span_id)`.
#[derive(Clone, Default)]
struct RequestMetaExt {
    csp_nonce: String,
    locale_tag: String,
    trace_hi: u64,
    trace_lo: u64,
    trace_span_id: u64,
    server_port: u16,
    remote_addr: String,
}

/// Zero-boxing Tower layer extracting `WebSocketUpgrade` ONLY on RFC 6455 upgrade requests.
#[derive(Clone, Copy, Default)]
struct WsUpgradeLayer;

impl<S> Layer<S> for WsUpgradeLayer {
    type Service = WsUpgradeService<S>;

    fn layer(&self, inner: S) -> Self::Service {
        WsUpgradeService { inner }
    }
}

#[derive(Clone)]
struct WsUpgradeService<S> {
    inner: S,
}

enum WsUpgradeFuture<F, E> {
    PassThrough(F),
    Upgrading(Pin<Box<dyn Future<Output = Result<http::Response<Body>, E>> + Send>>),
}

impl<F, E> Future for WsUpgradeFuture<F, E>
where
    F: Future<Output = Result<http::Response<Body>, E>>,
{
    type Output = Result<http::Response<Body>, E>;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        // SAFETY: `PassThrough` is structurally pinned; `Upgrading` holds an `Unpin` `Pin<Box<_>>`.
        unsafe {
            match self.get_unchecked_mut() {
                Self::PassThrough(f) => Pin::new_unchecked(f).poll(cx),
                Self::Upgrading(b) => b.as_mut().poll(cx),
            }
        }
    }
}

impl<S> Service<http::Request<Body>> for WsUpgradeService<S>
where
    S: Service<http::Request<Body>, Response = http::Response<Body>, Error = Infallible>
        + Clone
        + Send
        + 'static,
    S::Future: Send + 'static,
{
    type Response = http::Response<Body>;
    type Error = Infallible;
    type Future = WsUpgradeFuture<S::Future, Infallible>;

    fn poll_ready(&mut self, cx: &mut Context<'_>) -> Poll<Result<(), Self::Error>> {
        self.inner.poll_ready(cx)
    }

    fn call(&mut self, req: http::Request<Body>) -> Self::Future {
        let is_ws = req.headers().contains_key(SEC_WEBSOCKET_KEY)
            && req
                .headers()
                .get(UPGRADE)
                .and_then(|v| v.to_str().ok())
                .is_some_and(|v| v.eq_ignore_ascii_case("websocket"));
        if !is_ws {
            return WsUpgradeFuture::PassThrough(self.inner.call(req));
        }
        let clone = self.inner.clone();
        let mut ready = core::mem::replace(&mut self.inner, clone);
        WsUpgradeFuture::Upgrading(Box::pin(async move {
            let (mut parts, body) = req.into_parts();
            let slot = if let Ok(upgrade) = WebSocketUpgrade::from_request_parts(&mut parts, &()).await {
                let s = WsUpgradeSlot::new(upgrade);
                parts.extensions.insert(s.clone());
                Some(s)
            } else {
                None
            };
            let resp = ready.call(http::Request::from_parts(parts, body)).await?;
            if let Some(ws_resp) = slot.and_then(|s| s.take_response()) {
                return Ok(ws_resp);
            }
            Ok(resp)
        }))
    }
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
        // Validate against `effect_server::Route` immediately so malformed routes fail eagerly.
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

    /// Construct a real `effect_server::Route<Vec<String>>` for mounting on `effect_server::Router`.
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

    /// Construct a trailing-slash `effect_server::Route<Vec<String>>` for a traversal prefix
    /// (e.g. `/wiki/` alongside `/wiki` and `/wiki/{*traverse}`).
    fn build_effect_route_trailing_slash(segments: &[RouteSegment]) -> BridgeResult<Route<Vec<String>>> {
        let bare = Self::build_effect_route(segments)?;
        route! { prefix(bare), literal("/") }
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid trailing slash route"))
    }

    /// Reverse-generate an RFC 3986 path using `effect_server::Route`'s segment encoder.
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
                    let val = params
                        .iter()
                        .find(|(k, _)| k == name)
                        .map_or("", |(_, v)| *v);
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

enum ClResponse {
    Bytes {
        status: StatusCode,
        flags: u16,
        headers: Vec<(String, String)>,
        content_type: String,
        body: Bytes,
    },
    Stream {
        status: StatusCode,
        flags: u16,
        headers: Vec<(String, String)>,
        content_type: String,
        rx: mpsc::Receiver<Bytes>,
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
    responder: Option<oneshot::Sender<ClResponse>>,
}

struct SettledSyntheticResponse {
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

/// Focused `EffectEnvironment` for running `effect_server::Server`.
#[derive(EffectEnvironment)]
#[effect_environment(
    cancellation = cancellation,
    task_spawner(provider = TokioTasks, get = tasks),
)]
struct ServerEnv {
    cancellation: Cancellation,
    tasks: TokioTasks,
    tokio_handle: tokio::runtime::Handle,
    request: Option<Request>,
}

impl HasTokio for ServerEnv {
    fn tokio(&self) -> &tokio::runtime::Handle {
        &self.tokio_handle
    }
}

struct LiveServer {
    host: ServerHost,
    stop_tx: Option<oneshot::Sender<()>>,
    join_handle: Option<tokio::task::JoinHandle<()>>,
}

struct SharedServerCore {
    env: Arc<MandrillRuntimeEnv>,
    routes: MetadataLock<Vec<RegisteredRoute>>,
    stages: MetadataLock<Vec<PipelineStage>>,
    web_hooks: MetadataLock<Option<Arc<dyn WebRequestHooks>>>,
    active_requests: MetadataLock<BTreeMap<u64, ActiveHttpRequest>>,
    active_streams: MetadataLock<BTreeMap<u64, mpsc::Sender<Bytes>>>,
    active_ws: MetadataLock<BTreeMap<u64, mpsc::UnboundedSender<Message>>>,
    synthetic_responses: MetadataLock<BTreeMap<u64, SettledSyntheticResponse>>,
    synthetic_pending: MetadataLock<BTreeMap<u64, oneshot::Receiver<()>>>,
    next_req_id: AtomicU64,
    bound_port: AtomicU64,
    shutting_down: AtomicBool,
}

impl SharedServerCore {
    fn snapshot_stages(&self, phase: MandrillPipelinePhase) -> Vec<PipelineStage> {
        self.stages.with(|list| {
            let mut filtered: Vec<PipelineStage> = list
                .iter()
                .filter(|s| s.phase == phase)
                .cloned()
                .collect();
            filtered.sort_by_key(|s| s.order);
            filtered
        })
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
        let hook = self.web_hooks.with(|slot| slot.clone());
        let (nonce, locale) = hook.map_or_else(
            || (String::new(), String::new()),
            |h| h.prepare_request(headers),
        );
        (nonce, locale, trace_hi, trace_lo, trace_span_id)
    }

    fn apply_after_stages(&self, nonce: &str, response: &mut http::Response<Body>) {
        // Apply `effect_server_web::Security` defaults first so app-declared `After` pipeline stages
        // can override `X-Frame-Options`, `Referrer-Policy`, or custom headers cleanly.
        let hook = self.web_hooks.with(|slot| slot.clone());
        if let Some(h) = hook {
            h.apply_response_headers(nonce, response);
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

    fn effective_max_body_bytes(&self) -> usize {
        self.web_hooks
            .with(|slot| slot.as_ref().map(|h| h.max_body_bytes()))
            .filter(|&n| n > 0)
            .unwrap_or(DEFAULT_HTTP_MAX_BODY_BYTES)
    }

    /// Build a real `effect_server::Router<ServerError, ServerEnv>` mounting every registered route.
    fn build_effect_router(self: &Arc<Self>) -> BridgeResult<Router<ServerError, ServerEnv>> {
        let routes = self.routes.with(|list| list.clone());
        let mut r: Router<ServerError, ServerEnv> = router! {}
            .map_err(|_| (MandrillStatus::InternalDefect, "effect_server router init failed"))?;
        for reg in &routes {
            let method_set = parse_method_set(&reg.method)?;
            let eff_route = RegisteredRoute::build_effect_route(&reg.segments)?;
            let core = Arc::clone(self);
            let route_id = reg.route_id;
            let flags = reg.flags;
            let cap_names = Arc::new(reg.capture_names.clone());
            r = r.methods(method_set.clone(), eff_route, move |vals: Vec<String>| {
                let pairs: Vec<(String, String)> = cap_names
                    .iter()
                    .cloned()
                    .zip(vals)
                    .collect();
                make_cl_endpoint(Arc::clone(&core), route_id, flags, pairs)
            });
            // Traversal routes also accept both the bare prefix and arbitrary subpaths.
            if (flags & MANDRILL_ROUTE_FLAG_TRAVERSE) != 0 {
                if let Some((RouteSegment::CatchAll(tail_name), prefix_segs)) =
                    reg.segments.split_last()
                {
                    let has_bare = routes.iter().any(|other| {
                        other.route_id != reg.route_id && other.segments.len() == prefix_segs.len()
                            && other.segments.iter().zip(prefix_segs).all(|(a, b)| match (a, b) {
                                (RouteSegment::Literal(x), RouteSegment::Literal(y)) => x == y,
                                (RouteSegment::Capture(_), RouteSegment::Capture(_)) => true,
                                _ => false,
                            })
                    });
                    if !has_bare && !prefix_segs.is_empty() {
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
                            let pairs: Vec<(String, String)> =
                                cap_names.iter().cloned().zip(vals).collect();
                            make_cl_endpoint(Arc::clone(&core), route_id, flags, pairs)
                        });
                    }
                }
            }
        }
        let fallback_core = Arc::clone(self);
        r = r.fallback(make_cl_endpoint(fallback_core, 0, 0, Vec::new()));
        Ok(r)
    }

    async fn read_cl_request_body(&self, req: &Request, is_websocket: bool) -> Result<Vec<u8>, StatusCode> {
        if is_websocket {
            return Ok(Vec::new());
        }
        let max_bytes = self.effective_max_body_bytes();
        let limit = effect_server::BodyLimit::new(
            NonZeroUsize::new(max_bytes).unwrap_or(NonZeroUsize::MIN),
        );
        match req.read_bytes(limit).await {
            Ok(b) => Ok(b.to_vec()),
            Err(ServerError::Limit(_)) => Err(StatusCode::PAYLOAD_TOO_LARGE),
            Err(_) => Ok(Vec::new()),
        }
    }

    /// Hand an incoming `effect_server::Request` to CL via `EventRing` and await its linear response.
    async fn dispatch_cl_request(
        self: &Arc<Self>,
        req: Request,
        route_id: u32,
        route_flags: u32,
        captures: Vec<(String, String)>,
        preallocated_req_id: Option<u64>,
    ) -> Result<(u64, Option<WsUpgradeSlot>, ClResponse), StatusCode> {
        let req_id = preallocated_req_id
            .unwrap_or_else(|| self.next_req_id.fetch_add(1, Ordering::Relaxed));
        let ws_slot = req.with_extensions(|ext| ext.get::<WsUpgradeSlot>().cloned());
        let is_ws_route = (route_flags & MANDRILL_ROUTE_FLAG_WEBSOCKET) != 0;
        let is_websocket = ws_slot.is_some() && is_ws_route;
        let meta = req
            .with_extensions(|ext| ext.get::<RequestMetaExt>().cloned())
            .unwrap_or_default();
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

        let method = req.method().as_str().to_owned();
        let path = req.uri().path().to_owned();
        let query = req.uri().query().unwrap_or("").to_owned();
        let headers = collect_http_headers(req.headers());
        let protocol = format!("{:?}", req.version());
        let body = self.read_cl_request_body(&req, is_websocket).await?;

        let (tx, rx) = oneshot::channel::<ClResponse>();
        let active = ActiveHttpRequest {
            request_id: req_id,
            route_id,
            method,
            path,
            query,
            csp_nonce: meta.csp_nonce,
            locale_tag: meta.locale_tag,
            trace_hi: meta.trace_hi,
            trace_lo: meta.trace_lo,
            headers,
            captures,
            body,
            server_port: meta.server_port,
            is_websocket,
            secure_transport: false,
            remote_addr: if meta.remote_addr.is_empty() {
                String::from("127.0.0.1")
            } else {
                meta.remote_addr
            },
            protocol,
            responder: Some(tx),
        };
        self.active_requests.with(|m| {
            let _ = m.insert(req_id, active);
        });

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
            trace_id_hi: meta.trace_hi,
            trace_id_lo: meta.trace_lo,
            ..MandrillEvent::empty()
        };
        if self.env.event_ring.push_async(event).await.is_err() {
            self.active_requests.with(|m| {
                let _ = m.remove(&req_id);
            });
            return Err(StatusCode::SERVICE_UNAVAILABLE);
        }

        let response = rx.await;
        self.active_requests.with(|m| {
            let _ = m.remove(&req_id);
        });
        let Ok(cl_resp) = response else {
            return Err(StatusCode::INTERNAL_SERVER_ERROR);
        };
        Ok((req_id, ws_slot, cl_resp))
    }

    /// Convert a live `effect_server::Request` into an `effect_server::Reply` via CL settlement.
    async fn handle_request(
        self: Arc<Self>,
        req: Request,
        route_id: u32,
        route_flags: u32,
        captures: Vec<(String, String)>,
        preallocated_req_id: Option<u64>,
    ) -> Result<effect_server::Reply<ServerError, ServerEnv>, ServerError> {
        let (req_id, ws_slot, cl_resp) = match self
            .dispatch_cl_request(req, route_id, route_flags, captures, preallocated_req_id)
            .await
        {
            Ok(settled) => settled,
            Err(status) => {
                return Ok(reply! {
                    native(build_native_bytes_response(status, &[], "", Bytes::new()))
                });
            }
        };

        match cl_resp {
            ClResponse::Bytes {
                status,
                flags,
                headers,
                content_type,
                body,
            } => {
                if status == StatusCode::SWITCHING_PROTOCOLS
                    && let Some(slot) = ws_slot
                    && let Some(upgrade) = slot.take_upgrade()
                {
                    let custom_ping = (flags & MANDRILL_RESPONSE_FLAG_WS_CUSTOM_PING) != 0;
                    let core_ws = Arc::clone(&self);
                    let mut resp = upgrade
                        .on_upgrade(move |socket| {
                            drive_websocket(core_ws, req_id, custom_ping, socket)
                        })
                        .into_response();
                    for (k, v) in headers {
                        if let (Ok(hn), Ok(hv)) =
                            (HeaderName::from_bytes(k.as_bytes()), HeaderValue::from_str(&v))
                        {
                            resp.headers_mut().append(hn, hv);
                        }
                    }
                    slot.install_response(resp);
                    return Ok(reply! {
                        native(build_native_bytes_response(StatusCode::NO_CONTENT, &[], "", Bytes::new()))
                    });
                }
                Ok(reply! {
                    native(build_native_bytes_response(status, &headers, &content_type, body))
                })
            }
            ClResponse::Stream {
                status,
                flags,
                headers,
                content_type,
                rx,
            } => Ok(build_stream_reply(
                Arc::clone(&self),
                req_id,
                status,
                flags,
                headers,
                content_type,
                rx,
            )),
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
        let _ = tokio::time::timeout(
            Duration::from_millis(25),
            core.env.event_ring.push_async(ev),
        )
        .await;
    }
}

fn build_stream_reply(
    core: Arc<SharedServerCore>,
    req_id: u64,
    status: StatusCode,
    flags: u16,
    headers: Vec<(String, String)>,
    content_type: String,
    rx: mpsc::Receiver<Bytes>,
) -> effect_server::Reply<ServerError, ServerEnv> {
    let rx_slot = Arc::new(MetadataLock::new(Some(rx)));
    let body_prog = stream! {
        body |writer| {
            let core = Arc::clone(&core);
            let rx_slot = Arc::clone(&rx_slot);
            let mut maybe_rx = effect_sync! {
                once;
                body: move || rx_slot.with(Option::take),
            }?;
            while let Some(mut rx) = maybe_rx.take() {
                let core_wait = Arc::clone(&core);
                let (chunk, rx_back) = effect_try_future! {
                    once;
                    body: move |cancel| async move {
                        let next = tokio::select! {
                            biased;
                            _ = cancel.cancelled() => {
                                notify_stream_disconnect(&core_wait, req_id).await;
                                None
                            }
                            item = rx.recv() => item,
                        };
                        Ok::<_, ServerError>((next, rx))
                    },
                    on_error: core::convert::identity,
                }?;
                if let Some(bytes) = chunk {
                    stream! { write; writer: writer, bytes: bytes }?;
                    maybe_rx = Some(rx_back);
                } else {
                    break;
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
    let mut final_reply = if let Ok(bs) = effect_server::HttpStatus::new(status) {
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
    flags: u32,
    captures: Vec<(String, String)>,
) -> effect_server::Endpoint<ServerError, ServerEnv> {
    let captures = Arc::new(captures);
    endpoint! {
        let core = Arc::clone(&core);
        let captures = Arc::clone(&captures);
        effect_future! {
            exit_with_context;
            body: move |env: Arc<ServerEnv>, _ctx| {
                let core = Arc::clone(&core);
                let captures = Arc::clone(&captures);
                let req = env.request.as_ref().and_then(|r| r.try_clone().ok());
                async move {
                    let Some(req) = req else {
                        return Exit::Fail(ServerError::Invalid(
                            "missing request in ServerEnv".into(),
                        ));
                    };
                    match core
                        .handle_request(req, route_id, flags, (*captures).clone(), None)
                        .await
                    {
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

async fn drive_websocket(
    core: Arc<SharedServerCore>,
    conn_id: u64,
    custom_ping: bool,
    mut socket: WebSocket,
) {
    let (tx, mut rx) = mpsc::unbounded_channel::<Message>();
    core.active_ws.with(|m| {
        let _ = m.insert(conn_id, tx);
    });
    loop {
        tokio::select! {
            outbound = rx.recv() => {
                match outbound {
                    Some(msg) => {
                        let is_close = matches!(msg, Message::Close(_));
                        if socket.send(msg).await.is_err() || is_close {
                            break;
                        }
                    }
                    None => break,
                }
            }
            inbound = socket.recv() => {
                match inbound {
                    Some(Ok(Message::Text(text))) => {
                        emit_ws_payload(&core, conn_id, MandrillEventKind::WsMessageText, text.as_bytes()).await;
                    }
                    Some(Ok(Message::Binary(bin))) => {
                        emit_ws_payload(&core, conn_id, MandrillEventKind::WsMessageBytes, &bin).await;
                    }
                    Some(Ok(Message::Ping(data))) => {
                        if custom_ping {
                            emit_ws_payload(&core, conn_id, MandrillEventKind::WsPing, &data).await;
                        }
                    }
                    Some(Ok(Message::Pong(data))) => {
                        if custom_ping {
                            emit_ws_payload(&core, conn_id, MandrillEventKind::WsPong, &data).await;
                        }
                    }
                    Some(Ok(Message::Close(_)) | Err(_)) | None => break,
                }
            }
        }
    }
    core.active_ws.with(|m| {
        let _ = m.remove(&conn_id);
    });
    let _ = core
        .env
        .event_ring
        .push_async(MandrillEvent {
            kind: MandrillEventKind::WsDisconnect as u32,
            status: MandrillStatus::Ok.as_i32(),
            resource_id: conn_id,
            ..MandrillEvent::empty()
        })
        .await;
}

async fn emit_ws_payload(
    core: &SharedServerCore,
    conn_id: u64,
    kind: MandrillEventKind,
    data: &[u8],
) {
    let (aux_id, payload_ptr, payload_len) = core
        .env
        .payloads
        .pin(data)
        .unwrap_or((0, core::ptr::null(), 0));
    let pushed = core
        .env
        .event_ring
        .push_async(MandrillEvent {
            kind: kind as u32,
            status: MandrillStatus::Ok.as_i32(),
            op_id: 0,
            resource_id: conn_id,
            aux_id,
            payload_len,
            payload_ptr,
            ..MandrillEvent::empty()
        })
        .await;
    // ACL2 Domain 12: release pinned WS payload if EventRing push fails (e.g., shutdown).
    if pushed.is_err() && aux_id > 0 {
        let _ = core.env.payloads.release(aux_id);
    }
}

/// HTTP/H2C/WS server state owned by `MandrillRuntimeInner`.
pub struct ServerState {
    core: Arc<SharedServerCore>,
    live: MetadataLock<Option<LiveServer>>,
}

impl ServerState {
    #[must_use]
    pub fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            core: Arc::new(SharedServerCore {
                env,
                routes: MetadataLock::new(Vec::new()),
                stages: MetadataLock::new(Vec::new()),
                web_hooks: MetadataLock::new(None),
                active_requests: MetadataLock::new(BTreeMap::new()),
                active_streams: MetadataLock::new(BTreeMap::new()),
                active_ws: MetadataLock::new(BTreeMap::new()),
                synthetic_responses: MetadataLock::new(BTreeMap::new()),
                synthetic_pending: MetadataLock::new(BTreeMap::new()),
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

    /// Start a real `effect_server::Server` (`HttpProtocols::Http1And2` + `WebSockets`) on `addr`.
    fn assemble_effect_server(
        &self,
        rt: &MandrillRuntimeInner,
        listen: SocketAddr,
    ) -> BridgeResult<effect_server::Server<ServerError, ServerEnv>> {
        let eff_router = self.core.build_effect_router()?;
        let core_before = Arc::clone(&self.core);
        let core_after = Arc::clone(&self.core);
        let tasks = rt
            .env
            .tasks
            .try_clone()
            .map_err(|e| (map_memory_status(e), "TokioTasks clone refused"))?;
        let tokio_handle = rt.env.tasks.runtime().handle().clone();

        let policy = build_server_policy();
        let binding = server! {
            request_binding;
            body: move |req: Request| {
                let handle = tokio_handle.clone();
                let tasks = tasks.try_clone();
                effect_try_sync! {
                    once;
                    body: move || {
                        let tasks = tasks.map_err(ServerError::Memory)?;
                        let cancellation = req.cancellation().try_clone().map_err(ServerError::Memory)?;
                        Ok(Arc::new(ServerEnv {
                            cancellation,
                            tasks,
                            tokio_handle: handle,
                            request: Some(req),
                        }))
                    },
                    on_error: core::convert::identity,
                }
            },
        };
        server! {
            policy: policy,
            environment: binding,
            listen: listen,
            protocols: HttpProtocols::Http1And2,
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
            configure_app: |app: effect_server::native::axum::Router| Ok(app.layer(WsUpgradeLayer)),
        }
        .map_err(|_| (MandrillStatus::InternalDefect, "effect_server assembly failed"))
    }

    /// Start a real `effect_server::Server` (`HttpProtocols::Http1And2` + `WebSockets`) on `addr`.
    pub fn start_listener(&self, rt: &MandrillRuntimeInner, addr_str: &str) -> BridgeResult<u16> {
        let listen = SocketAddr::from_str(addr_str)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid listen socket address"))?;
        let eff_server = self.assemble_effect_server(rt, listen)?;
        let cancel = rt
            .env
            .cancellation
            .try_clone()
            .map_err(|e| (map_memory_status(e), "Cancellation clone refused"))?;

        let (port_tx, port_rx) = oneshot::channel::<Result<ServerHost, MandrillStatus>>();
        let (stop_tx, stop_rx) = oneshot::channel::<()>();
        let port_slot = Arc::new(MetadataLock::new(Some(port_tx)));
        let stop_slot = Arc::new(MetadataLock::new(Some(stop_rx)));
        let core_port = Arc::clone(&self.core);

        let root_env = Arc::new(ServerEnv {
            cancellation: cancel,
            tasks: rt
                .env
                .tasks
                .try_clone()
                .map_err(|e| (map_memory_status(e), "TokioTasks clone refused"))?,
            tokio_handle: rt.env.tasks.runtime().handle().clone(),
            request: None,
        });
        let (storage, execution, server_frames) = prepare_server_scope_memory(rt)?;
        let port_slot_err = Arc::clone(&port_slot);
        let host_eff = build_server_host_effect(
            eff_server, &storage, &execution, port_slot, stop_slot, core_port,
        );
        let handle = rt.env.tasks.runtime().handle().clone();
        let join_handle = handle.spawn(async move {
            let exit = effect! {
                run_with_frames;
                program: host_eff,
                environment: root_env,
                frames: server_frames,
            }
            .await;
            if let Some(tx) = port_slot_err.with(Option::take) {
                let _ = tx.send(Err(map_server_host_exit_status(&exit)));
            }
        });

        let bound_host = rt
            .env
            .tasks
            .runtime()
            .block_on(async { tokio::time::timeout(Duration::from_secs(5), port_rx).await })
            .map_err(|_| (MandrillStatus::Timeout, "effect_server listener startup timed out"))?
            .map_err(|_| (MandrillStatus::IoError, "effect_server listener failed to bind"))?
            .map_err(|st| (st, "effect_server listener startup failed"))?;
        let port = bound_host.address.port();
        self.live.with(|slot| {
            *slot = Some(LiveServer {
                host: bound_host,
                stop_tx: Some(stop_tx),
                join_handle: Some(join_handle),
            });
        });
        Ok(port)
    }

    /// Inject a zero-port synthetic HTTP request executed through the SAME `effect_server` routes & hooks.
    pub fn inject_synthetic_request(
        &self,
        rt: &MandrillRuntimeInner,
        req: &SyntheticHttpRequest<'_>,
    ) -> BridgeResult<u64> {
        let mut http_req =
            build_synthetic_http_request(req.method, req.path, req.query, req.headers, req.body)?;
        let (csp_nonce, locale_tag, trace_hi, trace_lo, trace_span_id) =
            self.core.apply_before_stages(http_req.headers_mut());
        let (matched_id, _matched_flags, captures) =
            self.match_route_for_synthetic(http_req.method(), http_req.uri().path());
        let req_id = self.core.next_req_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel::<ClResponse>();
        let active = ActiveHttpRequest {
            request_id: req_id,
            route_id: matched_id,
            method: http_req.method().as_str().to_owned(),
            path: http_req.uri().path().to_owned(),
            query: http_req.uri().query().unwrap_or("").to_owned(),
            csp_nonce: csp_nonce.clone(),
            locale_tag,
            trace_hi,
            trace_lo,
            headers: collect_http_headers(http_req.headers()),
            captures,
            body: req.body.to_vec(),
            server_port: 0,
            is_websocket: false,
            secure_transport: false,
            remote_addr: String::from("127.0.0.1"),
            protocol: format!("{:?}", http_req.version()),
            responder: Some(tx),
        };
        // Register synchronously before returning `req_id` so immediate `http_request_snapshot`
        // and `http_respond_bytes` calls never race the Tokio task scheduler.
        self.core.active_requests.with(|m| {
            let _ = m.insert(req_id, active);
        });
        let (done_tx, done_rx) = oneshot::channel::<()>();
        self.core.synthetic_pending.with(|m| {
            let _ = m.insert(req_id, done_rx);
        });
        let core = Arc::clone(&self.core);
        let spawned = rt.env.spawn_tracked_async_op_with_trace(
            crate::event_ring::InFlightMeta {
                op_id: crate::event_ring::HTTP_SYNTH_OP_BASE | req_id,
                subsystem: "http",
                label: "synthetic_request",
                resource_id: req_id,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id: trace_span_id,
            },
            settle_synthetic_request(
                core,
                SyntheticMeta {
                    req_id,
                    matched_id,
                    trace_hi,
                    trace_lo,
                    csp_nonce,
                },
                rx,
                done_tx,
            ),
        );
        if let Err(err) = spawned {
            self.core.active_requests.with(|m| {
                let _ = m.remove(&req_id);
            });
            self.core.synthetic_pending.with(|m| {
                let _ = m.remove(&req_id);
            });
            return Err(err);
        }
        Ok(req_id)
    }

    fn match_route_for_synthetic(&self, method: &Method, path: &str) -> (u32, u32, Vec<(String, String)>) {
        let path_segs: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
        self.core.routes.with(|list| {
            for reg in list.iter() {
                let method_ok = reg.method.trim().is_empty()
                    || reg.method == "*"
                    || reg.method.eq_ignore_ascii_case("ANY")
                    || reg.method.eq_ignore_ascii_case(method.as_str())
                    || (method == Method::HEAD && reg.method.eq_ignore_ascii_case("GET"));
                if !method_ok {
                    continue;
                }
                if let Some(caps) = match_segments(&reg.segments, &path_segs, (reg.flags & MANDRILL_ROUTE_FLAG_TRAVERSE) != 0) {
                    return (reg.route_id, reg.flags, caps);
                }
            }
            (0, 0, Vec::new())
        })
    }

    /// Non-destructive two-phase synthetic response read (`packed = true` for binary headers).
    pub fn read_synthetic_response(
        &self,
        request_id: u64,
        packed: bool,
        headers_cap: usize,
        body_cap: usize,
    ) -> BridgeResult<(u16, Vec<u8>, Vec<u8>, bool)> {
        if let Some(rx) = self.core.synthetic_pending.with(|m| m.remove(&request_id)) {
            let _ = self
                .core
                .env
                .tasks
                .runtime()
                .block_on(async { tokio::time::timeout(Duration::from_secs(5), rx).await });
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
        let status = StatusCode::from_u16(status_code)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid HTTP status code"))?;
        let tx = self.core.active_requests.with(|m| {
            m.get_mut(&request_id)
                .and_then(|req| req.responder.take())
                .ok_or((MandrillStatus::Closed, "HTTP request handle already settled or missing"))
        })?;
        tx.send(ClResponse::Bytes {
            status,
            flags,
            headers,
            content_type,
            body: Bytes::from(body),
        })
        .map_err(|_| (MandrillStatus::Closed, "HTTP request client disconnected"))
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
        let tx = self.core.active_requests.with(|m| {
            m.get_mut(&request_id)
                .and_then(|req| req.responder.take())
                .ok_or((MandrillStatus::Closed, "HTTP request handle already settled or missing"))
        })?;
        let (chunk_tx, chunk_rx) = mpsc::channel::<Bytes>(64);
        self.core.active_streams.with(|m| {
            let _ = m.insert(request_id, chunk_tx);
        });
        let stream_flags = flags | MANDRILL_RESPONSE_FLAG_STREAM;
        tx.send(ClResponse::Stream {
            status,
            flags: stream_flags,
            headers,
            content_type,
            rx: chunk_rx,
        })
        .map_err(|_| {
            self.core.active_streams.with(|m| {
                let _ = m.remove(&request_id);
            });
            (MandrillStatus::Closed, "HTTP stream client disconnected")
        })
    }

    pub fn stream_push_chunk(&self, request_id: u64, data: &[u8]) -> BridgeResult<()> {
        let sender = self
            .core
            .active_streams
            .with(|m| m.get(&request_id).cloned())
            .ok_or((MandrillStatus::NotFound, "HTTP stream handle not found"))?;
        sender
            .try_send(Bytes::copy_from_slice(data))
            .map_err(|err| match err {
                mpsc::error::TrySendError::Full(_) => (MandrillStatus::NoSlot, "HTTP stream backpressure full"),
                mpsc::error::TrySendError::Closed(_) => (MandrillStatus::Closed, "HTTP stream closed"),
            })
    }

    pub fn stream_finish(&self, request_id: u64) -> BridgeResult<()> {
        let removed = self.core.active_streams.with(|m| m.remove(&request_id));
        if removed.is_some() {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "HTTP stream handle not found"))
        }
    }

    pub fn ws_send(&self, conn_id: u64, msg: Message) -> BridgeResult<()> {
        let is_close = matches!(msg, Message::Close(_));
        let sender = self
            .core
            .active_ws
            .with(|m| m.get(&conn_id).cloned())
            .ok_or((MandrillStatus::NotFound, "WebSocket connection not found"))?;
        sender
            .send(msg)
            .map_err(|_| (MandrillStatus::Closed, "WebSocket connection closed"))?;
        if is_close {
            self.core.active_ws.with(|m| {
                let _ = m.remove(&conn_id);
            });
        }
        Ok(())
    }

    pub fn ws_send_text(&self, conn_id: u64, text: &str) -> BridgeResult<()> {
        self.ws_send(conn_id, Message::Text(Utf8Bytes::from(text.to_owned())))
    }

    pub fn ws_send_bytes(&self, conn_id: u64, data: &[u8]) -> BridgeResult<()> {
        self.ws_send(conn_id, Message::Binary(Bytes::copy_from_slice(data)))
    }

    pub fn ws_send_ping(&self, conn_id: u64, data: &[u8]) -> BridgeResult<()> {
        if data.len() > 125 {
            return Err((MandrillStatus::InvalidArg, "RFC 6455 Ping payload > 125 bytes"));
        }
        self.ws_send(conn_id, Message::Ping(Bytes::copy_from_slice(data)))
    }

    pub fn ws_send_pong(&self, conn_id: u64, data: &[u8]) -> BridgeResult<()> {
        if data.len() > 125 {
            return Err((MandrillStatus::InvalidArg, "RFC 6455 Pong payload > 125 bytes"));
        }
        self.ws_send(conn_id, Message::Pong(Bytes::copy_from_slice(data)))
    }

    pub fn ws_close(&self, conn_id: u64, code: u16, reason: &str) -> BridgeResult<()> {
        self.ws_send(
            conn_id,
            Message::Close(Some(CloseFrame {
                code,
                reason: Utf8Bytes::from(reason.to_owned()),
            })),
        )
    }

    /// Gracefully stop any running `effect_server::Server` and clear active state before leak audit.
    pub fn shutdown(&self) {
        self.core.shutting_down.store(true, Ordering::Release);
        self.core.active_ws.with(BTreeMap::clear);
        self.core.active_streams.with(BTreeMap::clear);
        self.core.active_requests.with(BTreeMap::clear);
        if let Some(mut live) = self.live.with(Option::take) {
            if let Some(tx) = live.stop_tx.take() {
                let _ = tx.send(());
            }
            live.host.stop();
            let join_handle = live.join_handle.take();
            drop(live);
            if let Some(mut join) = join_handle {
                self.core.env.tasks.runtime().block_on(async {
                    if tokio::time::timeout(Duration::from_secs(10), &mut join)
                        .await
                        .is_err()
                    {
                        join.abort();
                        let _ = join.await;
                    }
                });
            }
        }
        self.core.synthetic_pending.with(BTreeMap::clear);
        self.core.synthetic_responses.with(BTreeMap::clear);
    }
}

type ServerScopeFunding = (
    effect::EffectConstruction<ServerEnv, ServerError>,
    effect::PreparedScopedExecution<ServerError>,
    RunFrames,
);

struct SelectedServerDemand {
    exec: effect_server::PreparedHostExecutionDemand,
    work_layout: Layout,
    cleanup_layout: Layout,
    recipe_layout: Layout,
    cb_layout: Layout,
    panic_cfg: PreparedPanicConfig,
}

const HOST_CAPACITY_TIERS: &[(usize, usize)] = &[
    (32, 1),
    (24, 1),
    (16, 2),
    (16, 1),
    (12, 1),
    (8, 2),
    (8, 1),
    (4, 2),
    (4, 1),
    (2, 1),
    (1, 1),
];

fn collect_http_headers(headers: &http::HeaderMap) -> Vec<(String, String)> {
    headers
        .iter()
        .filter_map(|(k, v)| {
            v.to_str()
                .ok()
                .map(|val| (k.as_str().to_owned(), val.to_owned()))
        })
        .collect()
}

fn build_server_policy() -> effect_server::ServerPolicy<ServerError, ServerEnv> {
    server! {
        policy;
        body_policy: BodyPolicy {
            frames: NonZeroUsize::MIN.saturating_add(63),
            chunk_bytes: NonZeroUsize::MIN.saturating_add(65_535),
        },
        host_policy: HostPolicy {
            drain: Duration::from_secs(2),
        },
        native_error: core::convert::identity,
        on_error: |err| {
            let msg = format!("{err:?}");
            effect_sync! {
                once;
                body: move || reply! {
                    native(build_native_bytes_response(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        &[],
                        "text/plain",
                        Bytes::from(msg),
                    ))
                },
            }
        },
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

fn apply_before_routing(core: &SharedServerCore, mut routing: RoutingRequest) -> RoutingRequest {
    let (csp_nonce, locale_tag, trace_hi, trace_lo, trace_span_id) =
        core.apply_before_stages(&mut routing.parts_mut().headers);
    let port = u16::try_from(core.bound_port.load(Ordering::Relaxed)).unwrap_or(0);
    if let Ok(req) = routing.try_request() {
        req.insert_extension(RequestMetaExt {
            csp_nonce,
            locale_tag,
            trace_hi,
            trace_lo,
            trace_span_id,
            server_port: port,
            remote_addr: String::from("127.0.0.1"),
        });
    }
    routing
}

fn apply_after_response(
    core: &SharedServerCore,
    req: &Request,
    mut resp: http::Response<Body>,
) -> http::Response<Body> {
    let nonce = req
        .with_extensions(|e| e.get::<RequestMetaExt>().map(|m| m.csp_nonce.clone()))
        .unwrap_or_default();
    core.apply_after_stages(&nonce, &mut resp);
    resp
}

type ServerPortSlot = Arc<MetadataLock<Option<oneshot::Sender<Result<ServerHost, MandrillStatus>>>>>;
type ServerStopSlot = Arc<MetadataLock<Option<oneshot::Receiver<()>>>>;

fn build_server_host_effect(
    eff_server: effect_server::Server<ServerError, ServerEnv>,
    storage: &effect::EffectConstruction<ServerEnv, ServerError>,
    execution: &effect::PreparedScopedExecution<ServerError>,
    port_slot: ServerPortSlot,
    stop_slot: ServerStopSlot,
    core_port: Arc<SharedServerCore>,
) -> Effect<(), ServerError, ServerEnv> {
    server! {
        with_host;
        source: eff_server,
        storage: storage,
        execution: execution,
        body: move |host: ServerHost| {
            let port_slot = Arc::clone(&port_slot);
            let stop_slot = Arc::clone(&stop_slot);
            let core_port = Arc::clone(&core_port);
            let wait_host = host.try_clone();
            effect_try_future! {
                once;
                body: move |cancel| async move {
                    core_port.bound_port.store(u64::from(host.address.port()), Ordering::Relaxed);
                    if let Some(tx) = port_slot.with(Option::take) {
                        let _ = tx.send(Ok(host));
                    }
                    if let Some(stop_rx) = stop_slot.with(Option::take) {
                        tokio::select! {
                            _ = cancel.cancelled() => {}
                            _ = stop_rx => {}
                        }
                    } else {
                        let _ = cancel.cancelled().await;
                    }
                    if let Ok(h) = wait_host {
                        h.stop();
                    }
                    Ok::<(), ServerError>(())
                },
                on_error: core::convert::identity,
            }
        },
    }
}

const fn map_server_host_exit_status(exit: &Exit<(), ServerError>) -> MandrillStatus {
    match exit {
        Exit::Fail(ServerError::Memory(mem)) => map_memory_status(*mem),
        Exit::Fail(ServerError::Io(_)) => MandrillStatus::IoError,
        Exit::Fail(_) => MandrillStatus::ProtocolError,
        Exit::Interrupted => MandrillStatus::Cancelled,
        Exit::Die(_) | Exit::FinalizationFailed(_) | Exit::Success(()) => {
            MandrillStatus::InternalDefect
        }
    }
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

fn estimate_server_tier_bytes(
    exec: &effect_server::PreparedHostExecutionDemand,
    work_layout: Layout,
    cleanup_layout: Layout,
    panic_cfg: PreparedPanicConfig,
) -> Result<usize, MemoryError> {
    let scope_demand = exec.scope_limits.pool_demand::<ServerError>(exec.scopes)?;
    let d = frame_pool_demand(exec.recipe_frames, exec.recipe_frame_layout)?
        .checked_add(frame_pool_demand(
            exec.scope_callback_frames,
            exec.scope_callback_frame_layout,
        )?)?
        .checked_add(frame_pool_demand(
            exec.cleanup_buffers,
            exec.cleanup_frame_layout,
        )?)?
        .checked_add(run_frames_demand(
            exec.work_frames,
            work_layout,
            exec.cleanup_run_frames,
            cleanup_layout,
            exec.detached_cancellation_slots,
            exec.cancellation_listeners_per_slot,
            exec.child_cancellation_nodes,
            exec.child_cancellation_groups,
        )?)?
        .checked_add(prepared_cleanup_pool_demand::<ServerError>(
            exec.cleanup_buffers,
            exec.cleanup_entries_per_buffer,
        )?)?
        .checked_add(prepared_panic_pool_demand(panic_cfg)?)?;
    Ok(d.bytes
        .get()
        .saturating_add(scope_demand.storage_payload.get())
        .saturating_add(64 * 1024))
}

fn select_server_host_demand(server_budget: usize) -> BridgeResult<SelectedServerDemand> {
    let controls = PreparedRequestControlCapacity {
        inner_responses: 1,
        classification_receivers: 1,
        classification_versions: 1,
        selection_receivers: 1,
        selection_versions: 1,
        body_records: 2,
        body_listeners: 2,
    };
    let min_work = Layout::from_size_align(4096, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid server work layout"))?;
    for &(connections, requests_per_connection) in HOST_CAPACITY_TIERS {
        let cap = PreparedHostCapacity {
            connections,
            requests_per_connection,
            children_per_connection: requests_per_connection + 1,
            terminal_origins: connections * requests_per_connection + 2,
        };
        let Ok(mut exec) =
            PreparedServer::<ServerError, ServerEnv>::host_execution_demand::<()>(cap, controls, 0)
        else {
            continue;
        };
        let reqs = connections * requests_per_connection;
        // Account for per-request hook/binding/endpoint/stream combinators layered on the host.
        exec.recipe_frames = exec.recipe_frames.saturating_add(reqs * 4 + 8);
        exec.work_frames = exec.work_frames.saturating_add(reqs * 2 + 8);
        exec.cleanup_run_frames = exec.cleanup_run_frames.saturating_add(reqs * 2 + 8);
        exec.scopes = exec.scopes.saturating_add(reqs + 2);
        exec.scope_callback_frames = exec.scope_callback_frames.saturating_add(reqs * 2 + 4);
        exec.detached_cancellation_slots = exec.detached_cancellation_slots.saturating_add(reqs * 2 + 8);
        exec.child_cancellation_nodes = exec.child_cancellation_nodes.saturating_add(reqs * 2 + 12);
        exec.child_cancellation_groups = exec.child_cancellation_groups.saturating_add(4);
        exec.child_cancellation_links_per_group =
            exec.child_cancellation_links_per_group.saturating_add(reqs * 2 + 12);
        exec.cancellation_listeners_per_slot = exec.cancellation_listeners_per_slot.max(8);
        exec.cleanup_buffers = exec.cleanup_buffers.saturating_add(reqs * 2 + 8);
        exec.cleanup_entries_per_buffer = exec.cleanup_entries_per_buffer.max(8);
        exec.panic_slots = exec.panic_slots.saturating_add(reqs + 8);
        let Ok(work_layout) = layout_envelope(&[exec.work_frame_layout, min_work]) else {
            continue;
        };
        let Ok(cleanup_layout) = layout_envelope(&[exec.cleanup_run_frame_layout, min_work]) else {
            continue;
        };
        let recipe_layout = exec.recipe_frame_layout;
        let cb_layout = exec.scope_callback_frame_layout;
        let panic_cfg = PreparedPanicConfig {
            slots: exec.panic_slots.max(4),
            bytes_per_message: MemBytes::new(256),
            overflow: PanicMessageOverflow::Utf8Prefix,
        };
        if estimate_server_tier_bytes(&exec, work_layout, cleanup_layout, panic_cfg)
            .is_ok_and(|need| need <= server_budget)
        {
            return Ok(SelectedServerDemand {
                exec,
                work_layout,
                cleanup_layout,
                recipe_layout,
                cb_layout,
                panic_cfg,
            });
        }
    }
    Err((
        MandrillStatus::MemoryUnderbudget,
        "server_bytes insufficient for effect_server host execution demand",
    ))
}

fn prepare_server_run_frames(
    mem: &PreparedMemory<'static>,
    exec: &effect_server::PreparedHostExecutionDemand,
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

fn prepare_server_scope_memory(rt: &MandrillRuntimeInner) -> BridgeResult<ServerScopeFunding> {
    if rt.config.server_bytes == 0 {
        return Err((
            MandrillStatus::SubsystemDisabled,
            "server subsystem disabled (server_bytes == 0)",
        ));
    }
    let map_mem = |e: MemoryError| (map_memory_status(e), "server scope memory refused");
    let usage = rt.memory.usage(REGION_SERVER).map_err(map_mem)?;
    let server_budget = usage.committed.get().saturating_sub(usage.active_backing.get());
    let SelectedServerDemand {
        exec,
        work_layout,
        cleanup_layout,
        recipe_layout,
        cb_layout,
        panic_cfg,
    } = select_server_host_demand(server_budget)?;

    let mem = &rt.memory;
    let recipes = mem
        .frames(REGION_SERVER, exec.recipe_frames, recipe_layout)
        .map_err(map_mem)?;
    let server_frames =
        prepare_server_run_frames(mem, &exec, work_layout, cleanup_layout).map_err(map_mem)?;

    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<ServerError>::prepare(
            mem,
            REGION_SERVER,
            exec.cleanup_buffers,
            exec.cleanup_entries_per_buffer,
        )
        .map_err(map_mem)?,
        mem.frames(REGION_SERVER, exec.cleanup_buffers, exec.cleanup_frame_layout)
            .map_err(map_mem)?,
    );
    let panics = PreparedPanicPool::prepare(mem, REGION_SERVER, panic_cfg).map_err(map_mem)?;
    let pool = effect_scope! {
        prepare_pool;
        memory: mem,
        metadata: REGION_SERVER,
        scopes: exec.scopes,
        limits: exec.scope_limits,
        callbacks: mem
            .frames(REGION_SERVER, exec.scope_callback_frames, cb_layout)
            .map_err(map_mem)?,
        cleanup: cleanup,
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
        on_capacity: ServerError::Memory,
    }
    .map_err(map_mem)?;
    Ok((storage, execution, server_frames))
}

struct SyntheticMeta {
    req_id: u64,
    matched_id: u32,
    trace_hi: u64,
    trace_lo: u64,
    csp_nonce: String,
}

async fn settle_synthetic_request(
    core: Arc<SharedServerCore>,
    meta: SyntheticMeta,
    mut rx: oneshot::Receiver<ClResponse>,
    done_tx: oneshot::Sender<()>,
) {
    let event = MandrillEvent {
        kind: MandrillEventKind::HttpRequest as u32,
        status: MandrillStatus::Ok.as_i32(),
        resource_id: meta.req_id,
        aux_id: u64::from(meta.matched_id),
        trace_id_hi: meta.trace_hi,
        trace_id_lo: meta.trace_lo,
        ..MandrillEvent::empty()
    };
    let cl_resp = tokio::select! {
        biased;
        resp = &mut rx => resp.ok(),
        pushed = core.env.event_ring.push_async(event) => {
            if pushed.is_ok() { rx.await.ok() } else { None }
        }
    };
    core.active_requests.with(|m| {
        let _ = m.remove(&meta.req_id);
    });
    let mut resp = match cl_resp {
        Some(ClResponse::Bytes { status, headers, content_type, body, .. }) => {
            build_native_bytes_response(status, &headers, &content_type, body)
        }
        Some(ClResponse::Stream { status, flags, headers, content_type, mut rx }) => {
            let mut collected = Vec::new();
            while let Some(chunk) = rx.recv().await {
                collected.extend_from_slice(&chunk);
            }
            let is_sse = (flags & MANDRILL_RESPONSE_FLAG_SSE) != 0;
            let media_str = if !content_type.is_empty() {
                content_type
            } else if is_sse {
                String::from("text/event-stream; charset=utf-8")
            } else {
                String::from("application/octet-stream")
            };
            build_native_bytes_response(status, &headers, &media_str, Bytes::from(collected))
        }
        None => build_native_bytes_response(
            StatusCode::INTERNAL_SERVER_ERROR,
            &[],
            "",
            Bytes::new(),
        ),
    };
    core.apply_after_stages(&meta.csp_nonce, &mut resp);
    let status = resp.status().as_u16();
    let resp_headers: Vec<(String, String)> = resp
        .headers()
        .iter()
        .filter_map(|(k, v)| {
            v.to_str()
                .ok()
                .map(|val| (k.as_str().to_owned(), val.to_owned()))
        })
        .collect();
    let body_bytes = to_bytes(resp.into_body(), 16 * 1024 * 1024)
        .await
        .map_or_default(|b| b.to_vec());
    core.synthetic_responses.with(|m| {
        let _ = m.insert(
            meta.req_id,
            SettledSyntheticResponse {
                status,
                headers: resp_headers,
                body: body_bytes,
            },
        );
    });
    let _ = done_tx.send(());
}

fn match_segments(
    pattern: &[RouteSegment],
    actual: &[&str],
    allow_traverse_prefix: bool,
) -> Option<Vec<(String, String)>> {
    let mut captures = Vec::new();
    for (idx, seg) in pattern.iter().enumerate() {
        match seg {
            RouteSegment::Literal(lit) => {
                if actual.get(idx).copied() != Some(lit.as_str()) {
                    return None;
                }
            }
            RouteSegment::Capture(name) => {
                let raw = *actual.get(idx)?;
                captures.push((name.clone(), raw.to_owned()));
            }
            RouteSegment::CatchAll(name) => {
                let tail = actual.get(idx..).unwrap_or(&[]).join("/");
                captures.push((name.clone(), tail));
                return Some(captures);
            }
        }
    }
    if actual.len() == pattern.len() {
        Some(captures)
    } else if allow_traverse_prefix && actual.len() > pattern.len() {
        let tail = actual.get(pattern.len()..).unwrap_or(&[]).join("/");
        captures.push((String::from("subpath"), tail));
        Some(captures)
    } else {
        None
    }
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
