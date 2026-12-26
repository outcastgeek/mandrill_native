//! ASGI 3.0 WebSocket bridge backed by `REGION_WEBSOCKET`.
//!
//! Pairs a catch-all Tower upgrade extractor (installed via untouched `Server::configure_app`)
//! with regional `WebSocketOptions`, `effect::PreparedSemaphore`, and `PinnedValue<'static, WebSocket>`
//! for full-duplex `websocket.connect` / `accept` / `receive` / `send` / `close`.

use crate::abi::{
    ASGI_EVENT_WS_CONNECT, ASGI_EVENT_WS_DISCONNECT, ASGI_EVENT_WS_RECEIVE_BYTES,
    ASGI_EVENT_WS_RECEIVE_TEXT, AsgiForeignBytes, AsgiHeaderPair, AsgiHostCapacities,
    AsgiMojoOwnedBytes, AsgiReceiveEvent, AsgiSlice, AsgiStatus,
};
use crate::bytes_bridge::{
    BridgeAllocatorCache, mojo_owned_to_bytes, mojo_static_to_bytes, take_foreign_bytes,
};
use crate::http_bridge::{CommittedResponse, parse_and_validate_headers};
use crate::memory_bridge::REGION_WEBSOCKET;
use crate::wake_bridge::WakeBridge;
use effect::memory::{
    FramePool, FrameReservation, MemoryError, PinnedValue, PreparedMemory, RegionAllocator,
    RegionalOwner,
};
use effect::{
    Cancellation, PreparedCancellationPool, PreparedSemaphore, PreparedSemaphoreError,
    PreparedSemaphorePermit, WebSocketLimits, WebSocketMetadataCapacity, WebSocketMetadataMemory,
};
use effect_server::native::axum::Router;
use effect_server::native::axum::body::Body;
use effect_server::native::axum::extract::FromRequestParts;
use effect_server::native::axum::extract::ws::{
    CloseFrame, Message, Utf8Bytes, WebSocket, WebSocketUpgrade, close_code,
};
use effect_server::native::axum::response::IntoResponse;
use effect_server::native::bytes::Bytes;
use effect_server::native::http::{self, StatusCode};
use effect::memory::MetadataLock;
use effect_server::native::tower::{Layer, Service};
use effect_server::{OutputLimit, WebSocketOptions};
use futures_core::Stream;
use futures_util::Sink;
use std::alloc::Layout;
use std::convert::Infallible;
use std::future::Future;
use std::num::NonZeroUsize;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::sync::oneshot;

/// Minimal `WebSocketMetadataCapacity` needed to build an empty `WebSocketProtocols` set
/// inside `REGION_WEBSOCKET` for `effect_server::Server::websockets`.
#[must_use]
pub const fn ws_metadata_capacity() -> WebSocketMetadataCapacity {
    WebSocketMetadataCapacity {
        uris: 0,
        uri_bytes: 0,
        protocol_sets: 1,
        protocols_per_set: 0,
        protocol_bytes: 0,
        close_descriptions: 0,
        close_description_bytes: 0,
    }
}

/// Exact frame layout of one live pinned `axum::extract::ws::WebSocket` stored in `REGION_WEBSOCKET`.
#[must_use]
pub const fn ws_socket_frame_layout() -> Layout {
    Layout::new::<WebSocket>()
}

/// Construct `effect_server::WebSocketOptions` directly inside `REGION_WEBSOCKET` so
/// `Server::websockets(&storage.construction, options)` publishes checked regional limits on every request.
///
/// # Errors
/// Propagates `MemoryError` if `REGION_WEBSOCKET` lacks space for metadata or options ownership.
pub fn prepare_websocket_options(
    memory: &PreparedMemory<'static>,
    capacities: &AsgiHostCapacities,
) -> Result<RegionalOwner<WebSocketOptions, RegionAllocator<'static>>, MemoryError> {
    let read_bytes = usize::try_from(capacities.ws_read_buffer_bytes)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let write_bytes = usize::try_from(capacities.ws_write_buffer_bytes)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let max_write_bytes = usize::try_from(capacities.ws_max_write_buffer_bytes)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let max_frame_bytes = usize::try_from(capacities.ws_max_frame_bytes)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let max_message_bytes = usize::try_from(capacities.ws_max_message_bytes)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    if max_write_bytes <= write_bytes || capacities.drain_timeout_ms == 0 {
        return Err(MemoryError::InvalidLayout);
    }
    let close_timeout = Duration::from_millis(u64::from(capacities.drain_timeout_ms));

    let metadata =
        WebSocketMetadataMemory::prepare(memory, REGION_WEBSOCKET, ws_metadata_capacity())?;
    let protocols = metadata.protocols(core::iter::empty())?;

    let options = WebSocketOptions {
        read_buffer_bytes: NonZeroUsize::new(read_bytes).ok_or(MemoryError::InvalidLayout)?,
        write_buffer_bytes: NonZeroUsize::new(write_bytes).ok_or(MemoryError::InvalidLayout)?,
        max_write_buffer_bytes: NonZeroUsize::new(max_write_bytes)
            .ok_or(MemoryError::InvalidLayout)?,
        max_frame_bytes: NonZeroUsize::new(max_frame_bytes).ok_or(MemoryError::InvalidLayout)?,
        limits: WebSocketLimits {
            max_message_bytes: NonZeroUsize::new(max_message_bytes)
                .ok_or(MemoryError::InvalidLayout)?,
            receive_buffer_bytes: NonZeroUsize::new(read_bytes)
                .ok_or(MemoryError::InvalidLayout)?,
            close_timeout,
        },
        protocols,
        accept_unmasked_frames: false,
    };
    RegionalOwner::try_new_in(options, memory.allocator(REGION_WEBSOCKET)?)
}

/// Request extension holding a lazily extracted `axum::extract::ws::WebSocketUpgrade`.
#[derive(Clone)]
pub struct AsgiUpgradeSlot(Arc<MetadataLock<Option<WebSocketUpgrade>>>);

impl AsgiUpgradeSlot {
    #[must_use]
    pub fn take(&self) -> Option<WebSocketUpgrade> {
        self.0.with(Option::take)
    }
}

/// Fast check whether an incoming HTTP request carries standard RFC 6455 WebSocket upgrade headers.
/// Checks `sec-websocket-key` first so normal HTTP requests short-circuit in a single header probe.
#[must_use]
pub fn looks_like_ws_upgrade_headers(headers: &http::HeaderMap) -> bool {
    if !headers.contains_key(http::header::SEC_WEBSOCKET_KEY) {
        return false;
    }
    headers
        .get(http::header::UPGRADE)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.eq_ignore_ascii_case("websocket"))
}

/// Zero-boxing Tower `Layer` extracting `WebSocketUpgrade` ONLY on RFC 6455 upgrade requests.
/// All normal HTTP requests pass directly through to the inner service with zero heap boxing.
#[derive(Clone, Copy, Debug, Default)]
pub struct WsUpgradeLayer;

impl<S> Layer<S> for WsUpgradeLayer {
    type Service = WsUpgradeService<S>;

    fn layer(&self, inner: S) -> Self::Service {
        WsUpgradeService { inner }
    }
}

/// Zero-boxing Tower `Service` paired with `WsUpgradeLayer`.
#[derive(Clone, Debug)]
pub struct WsUpgradeService<S> {
    inner: S,
}

/// Stack enum future avoiding `Box::pin` for every non-WebSocket HTTP request.
pub enum WsUpgradeFuture<F, E> {
    PassThrough(F),
    Upgrading(Pin<Box<dyn Future<Output = Result<http::Response<Body>, E>> + Send>>),
}

impl<F, E> Future for WsUpgradeFuture<F, E>
where
    F: Future<Output = Result<http::Response<Body>, E>>,
{
    type Output = Result<http::Response<Body>, E>;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        // SAFETY: structural pin projection — `PassThrough(f)` is never moved out while pinned,
        // and `Upgrading(boxed)` is `Unpin`.
        unsafe {
            match self.get_unchecked_mut() {
                Self::PassThrough(fut) => Pin::new_unchecked(fut).poll(cx),
                Self::Upgrading(boxed) => boxed.as_mut().poll(cx),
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
        if !looks_like_ws_upgrade_headers(req.headers()) {
            return WsUpgradeFuture::PassThrough(self.inner.call(req));
        }
        let clone = self.inner.clone();
        let mut ready_inner = core::mem::replace(&mut self.inner, clone);
        WsUpgradeFuture::Upgrading(Box::pin(async move {
            let (mut parts, body) = req.into_parts();
            if let Ok(upgrade) = WebSocketUpgrade::from_request_parts(&mut parts, &()).await {
                parts
                    .extensions
                    .insert(AsgiUpgradeSlot(Arc::new(MetadataLock::new(Some(upgrade)))));
            }
            let req = http::Request::from_parts(parts, body);
            ready_inner.call(req).await
        }))
    }
}

/// Install the zero-boxing catch-all WebSocket upgrade extractor onto `axum::Router` via `Server::configure_app`.
/// Any path carrying valid RFC 6455 upgrade headers gets an `AsgiUpgradeSlot` extension.
pub fn install_catch_all_ws_extractor(router: Router) -> Router {
    router.layer(WsUpgradeLayer)
}

struct WsRegionPools {
    semaphore: PreparedSemaphore,
    socket_frames: FramePool<'static>,
    shutdown: Cancellation,
}

/// Bounded active WebSocket admission gate backed by `effect::PreparedSemaphore`, a
/// `FramePool<'static>` for pinned `WebSocket` objects, and a host-shutdown `Cancellation`
/// token directly inside `REGION_WEBSOCKET`.
pub struct WsConnectionCounter {
    pools: Option<WsRegionPools>,
}

impl WsConnectionCounter {
    /// Prepare the `PreparedSemaphore`, pinned `WebSocket` frame pool, and host-shutdown
    /// `Cancellation` token inside `REGION_WEBSOCKET`.
    ///
    /// # Errors
    /// Propagates `MemoryError` if `REGION_WEBSOCKET` lacks capacity for the semaphore, frames,
    /// or cancellation listeners.
    pub fn prepare(memory: &PreparedMemory<'static>, max: usize) -> Result<Self, MemoryError> {
        let Some(permits) = NonZeroUsize::new(max) else {
            return Ok(Self { pools: None });
        };
        let semaphore = PreparedSemaphore::prepare(memory, REGION_WEBSOCKET, permits, max, 0)
            .map_err(|err| match err {
                PreparedSemaphoreError::Memory(mem) => mem,
                PreparedSemaphoreError::Semaphore(_) => MemoryError::InvalidLayout,
            })?;
        let socket_frames = memory.frames(REGION_WEBSOCKET, max, ws_socket_frame_layout())?;
        // Exactly 1 shutdown listener per semaphore-admitted WebSocket connection (`max`).
        let shutdown_pool = PreparedCancellationPool::prepare(memory, REGION_WEBSOCKET, 1, max)?;
        let shutdown = shutdown_pool.reserve()?;
        Ok(Self {
            pools: Some(WsRegionPools {
                semaphore,
                socket_frames,
                shutdown,
            }),
        })
    }

    #[must_use]
    pub const fn empty() -> Self {
        Self { pools: None }
    }

    /// Retain the same regional semaphore, socket frame pool, and shutdown token without global
    /// heap allocation.
    ///
    /// # Errors
    /// Propagates `MemoryError` if regional owner limits are exceeded.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let pools = match &self.pools {
            Some(p) => Some(WsRegionPools {
                semaphore: p.semaphore.try_clone()?,
                socket_frames: p.socket_frames.try_clone()?,
                shutdown: p.shutdown.try_clone()?,
            }),
            None => None,
        };
        Ok(Self { pools })
    }

    /// Signal all active upgraded WebSocket sessions that the host is shutting down.
    pub fn request_shutdown(&self) {
        if let Some(pools) = &self.pools {
            let _ = pools.shutdown.request();
        }
    }

    /// Clone the host-shutdown `Cancellation` token for an active WebSocket driver.
    ///
    /// # Errors
    /// Propagates `MemoryError` if regional owner limits are exceeded.
    pub fn shutdown_cancellation(&self) -> Result<Option<Cancellation>, MemoryError> {
        self.pools
            .as_ref()
            .map_or_else(|| Ok(None), |pools| pools.shutdown.try_clone().map(Some))
    }

    /// Acquire one `PreparedSemaphorePermit` and reserve its pinned `REGION_WEBSOCKET` frame.
    #[must_use]
    pub fn try_acquire(&self) -> Option<WsConnectionPermit> {
        let pools = self.pools.as_ref()?;
        if pools.shutdown.is_requested() {
            return None;
        }
        let permit = pools
            .semaphore
            .try_acquire_now(NonZeroUsize::MIN)
            .ok()
            .flatten()?;
        let socket_frame = pools.socket_frames.reserve::<WebSocket>().ok()?;
        Some(WsConnectionPermit {
            socket_frame,
            permit,
        })
    }
}

/// RAII permit retaining one `PreparedSemaphorePermit` and one `REGION_WEBSOCKET` socket frame.
pub struct WsConnectionPermit {
    socket_frame: FrameReservation<'static, WebSocket>,
    permit: PreparedSemaphorePermit,
}

impl WsConnectionPermit {
    fn into_parts(
        self,
    ) -> (
        FrameReservation<'static, WebSocket>,
        PreparedSemaphorePermit,
    ) {
        (self.socket_frame, self.permit)
    }
}

enum WsInbound {
    Bytes(Bytes),
    Text(Bytes),
    Disconnect(u16, Bytes),
}

#[allow(clippy::struct_excessive_bools)]
struct WsState {
    upgrade: Option<WebSocketUpgrade>,
    ws_options: Option<RegionalOwner<WebSocketOptions, RegionAllocator<'static>>>,
    head_tx: Option<oneshot::Sender<CommittedResponse>>,
    socket_rx: Option<oneshot::Receiver<WebSocket>>,
    socket_frame: Option<FrameReservation<'static, WebSocket>>,
    socket: Option<PinnedValue<'static, WebSocket>>,
    connect_delivered: bool,
    accepted: bool,
    closed: bool,
    disconnect_delivered: bool,
    mojo_wants_receive: bool,
    mojo_wants_send: bool,
    pending_inbound: Option<WsInbound>,
    pending_outbound: Option<Message>,
    outbound_flushing: bool,
    close_after_flush: bool,
}

struct StandaloneWsLimits {
    max_message: usize,
    max_frame: usize,
    read_buf: usize,
    write_buf: usize,
    max_write_buf: usize,
}

fn validated_standalone_ws_limits(
    capacities: &AsgiHostCapacities,
) -> Result<StandaloneWsLimits, AsgiStatus> {
    let max_message =
        usize::try_from(capacities.ws_max_message_bytes).map_err(|_| AsgiStatus::Config)?;
    let max_frame =
        usize::try_from(capacities.ws_max_frame_bytes).map_err(|_| AsgiStatus::Config)?;
    let read_buf =
        usize::try_from(capacities.ws_read_buffer_bytes).map_err(|_| AsgiStatus::Config)?;
    let write_buf =
        usize::try_from(capacities.ws_write_buffer_bytes).map_err(|_| AsgiStatus::Config)?;
    let max_write_buf =
        usize::try_from(capacities.ws_max_write_buffer_bytes).map_err(|_| AsgiStatus::Config)?;
    if max_message == 0
        || max_frame == 0
        || read_buf == 0
        || write_buf == 0
        || max_write_buf <= write_buf
    {
        return Err(AsgiStatus::Config);
    }
    Ok(StandaloneWsLimits {
        max_message,
        max_frame,
        read_buf,
        write_buf,
        max_write_buf,
    })
}

/// Live ASGI 3.0 WebSocket invocation state.
pub struct WsInvocation {
    memory: RegionalOwner<PreparedMemory<'static>, RegionAllocator<'static>>,
    bridge_allocator: BridgeAllocatorCache,
    capacities: AsgiHostCapacities,
    wake_bridge: Arc<WakeBridge>,
    committed: AtomicBool,
    peer_disconnected: AtomicBool,
    state: MetadataLock<WsState>,
    /// Held after `state` so the pinned `WebSocket` frame drops before returning the semaphore permit.
    _permit: PreparedSemaphorePermit,
}

impl WsInvocation {
    #[must_use]
    pub fn new(
        memory: RegionalOwner<PreparedMemory<'static>, RegionAllocator<'static>>,
        capacities: AsgiHostCapacities,
        upgrade: WebSocketUpgrade,
        ws_options: Option<RegionalOwner<WebSocketOptions, RegionAllocator<'static>>>,
        head_tx: oneshot::Sender<CommittedResponse>,
        wake_bridge: Arc<WakeBridge>,
        permit: WsConnectionPermit,
    ) -> Self {
        let (socket_frame, permit) = permit.into_parts();
        Self {
            memory,
            bridge_allocator: BridgeAllocatorCache::new(),
            capacities,
            wake_bridge,
            committed: AtomicBool::new(false),
            peer_disconnected: AtomicBool::new(false),
            state: MetadataLock::new(WsState {
                upgrade: Some(upgrade),
                ws_options,
                head_tx: Some(head_tx),
                socket_rx: None,
                socket_frame: Some(socket_frame),
                socket: None,
                connect_delivered: false,
                accepted: false,
                closed: false,
                disconnect_delivered: false,
                mojo_wants_receive: false,
                mojo_wants_send: false,
                pending_inbound: None,
                pending_outbound: None,
                outbound_flushing: false,
                close_after_flush: false,
            }),
            _permit: permit,
        }
    }

    #[must_use]
    pub fn is_committed(&self) -> bool {
        self.committed.load(Ordering::Acquire)
    }

    pub fn try_receive(&self, out_event: &mut AsgiReceiveEvent) -> AsgiStatus {
        enum ReceiveDecision {
            Connect,
            Inbound(WsInbound),
            Disconnected,
            AbnormalDisconnect,
            Pending,
        }
        let decision = self.state.with(|guard| {
            if !guard.connect_delivered {
                guard.connect_delivered = true;
                return ReceiveDecision::Connect;
            }
            if let Some(msg) = guard.pending_inbound.take() {
                if matches!(msg, WsInbound::Disconnect(_, _)) {
                    guard.disconnect_delivered = true;
                }
                return ReceiveDecision::Inbound(msg);
            }
            if guard.disconnect_delivered || guard.closed {
                return ReceiveDecision::Disconnected;
            }
            if self.peer_disconnected.load(Ordering::Acquire) {
                guard.disconnect_delivered = true;
                return ReceiveDecision::AbnormalDisconnect;
            }
            guard.mojo_wants_receive = true;
            ReceiveDecision::Pending
        });

        match decision {
            ReceiveDecision::Connect => {
                *out_event = AsgiReceiveEvent {
                    kind: ASGI_EVENT_WS_CONNECT,
                    more_body: 0,
                    close_code: 0,
                    pad: 0,
                    payload: AsgiForeignBytes::empty(),
                };
                AsgiStatus::Ok
            }
            ReceiveDecision::Inbound(WsInbound::Bytes(bytes)) => {
                let foreign = match self.bridge_allocator.lease(&self.memory, bytes) {
                    Ok(f) => f,
                    Err(status) => return status,
                };
                *out_event = AsgiReceiveEvent {
                    kind: ASGI_EVENT_WS_RECEIVE_BYTES,
                    more_body: 0,
                    close_code: 0,
                    pad: 0,
                    payload: foreign,
                };
                AsgiStatus::Ok
            }
            ReceiveDecision::Inbound(WsInbound::Text(bytes)) => {
                let foreign = match self.bridge_allocator.lease(&self.memory, bytes) {
                    Ok(f) => f,
                    Err(status) => return status,
                };
                *out_event = AsgiReceiveEvent {
                    kind: ASGI_EVENT_WS_RECEIVE_TEXT,
                    more_body: 0,
                    close_code: 0,
                    pad: 0,
                    payload: foreign,
                };
                AsgiStatus::Ok
            }
            ReceiveDecision::Inbound(WsInbound::Disconnect(code, reason)) => {
                let payload = if reason.is_empty() {
                    AsgiForeignBytes::empty()
                } else {
                    match self.bridge_allocator.lease(&self.memory, reason) {
                        Ok(f) => f,
                        Err(status) => return status,
                    }
                };
                *out_event = AsgiReceiveEvent {
                    kind: ASGI_EVENT_WS_DISCONNECT,
                    more_body: 0,
                    close_code: code,
                    pad: 0,
                    payload,
                };
                AsgiStatus::Ok
            }
            ReceiveDecision::Disconnected => AsgiStatus::Disconnected,
            ReceiveDecision::AbnormalDisconnect => {
                *out_event = AsgiReceiveEvent {
                    kind: ASGI_EVENT_WS_DISCONNECT,
                    more_body: 0,
                    close_code: close_code::ABNORMAL,
                    pad: 0,
                    payload: AsgiForeignBytes::empty(),
                };
                AsgiStatus::Ok
            }
            ReceiveDecision::Pending => AsgiStatus::Pending,
        }
    }

    /// Accept the WebSocket upgrade (`websocket.accept`), negotiating optional subprotocol
    /// and extra headers, and committing the 101 Switching Protocols response.
    ///
    /// # Safety
    /// `headers_ptr` must be valid for `header_count` readable entries when `header_count > 0`.
    pub unsafe fn send_ws_accept(
        &self,
        subprotocol: AsgiSlice,
        headers_ptr: *const AsgiHeaderPair,
        header_count: usize,
    ) -> AsgiStatus {
        // SAFETY: slice pointer is valid for the synchronous FFI call duration.
        let Some(subproto_bytes) = (unsafe { subprotocol.as_bytes() }) else {
            return AsgiStatus::Invalid;
        };
        let subproto_str = if subproto_bytes.is_empty() {
            None
        } else {
            let Ok(s) = core::str::from_utf8(subproto_bytes) else {
                return AsgiStatus::Invalid;
            };
            Some(s.to_owned())
        };

        let Ok(max_fields) = usize::try_from(self.capacities.max_response_header_fields) else {
            return AsgiStatus::Config;
        };
        let Ok(max_bytes) = usize::try_from(self.capacities.max_response_header_bytes) else {
            return AsgiStatus::Config;
        };
        if max_fields == 0 || max_bytes == 0 {
            return AsgiStatus::Config;
        }
        let extra_headers = match unsafe {
            parse_and_validate_headers(
                headers_ptr,
                header_count,
                max_fields,
                max_bytes,
                OutputLimit::HeadFields,
                OutputLimit::HeadBytes,
            )
        } {
            Ok(h) => h,
            Err(status) => return status,
        };

        let committed = self.state.with(|guard| {
            if guard.accepted || guard.closed {
                return Err(AsgiStatus::Protocol);
            }
            // Validate fallback WebSocket limits BEFORE consuming `upgrade` / `head_tx`.
            let standalone_ws_limits = if guard.ws_options.is_none() {
                Some(validated_standalone_ws_limits(&self.capacities)?)
            } else {
                None
            };
            let Some(mut upgrade) = guard.upgrade.take() else {
                return Err(AsgiStatus::Protocol);
            };
            let Some(head_tx) = guard.head_tx.take() else {
                return Err(AsgiStatus::Protocol);
            };

            // Prefer regional `WebSocketOptions` stored in `REGION_WEBSOCKET`,
            // using exact validated `AsgiHostCapacities` when invoked standalone.
            let opts_owner = guard.ws_options.take();
            if let Some(opts) = opts_owner.as_deref() {
                upgrade = upgrade
                    .max_message_size(opts.limits.max_message_bytes.get())
                    .max_frame_size(opts.max_frame_bytes.get())
                    .read_buffer_size(opts.read_buffer_bytes.get())
                    .write_buffer_size(opts.write_buffer_bytes.get())
                    .max_write_buffer_size(opts.max_write_buffer_bytes.get())
                    .accept_unmasked_frames(opts.accept_unmasked_frames);
            } else if let Some(limits) = standalone_ws_limits {
                upgrade = upgrade
                    .max_message_size(limits.max_message)
                    .max_frame_size(limits.max_frame)
                    .read_buffer_size(limits.read_buf)
                    .write_buffer_size(limits.write_buf)
                    .max_write_buffer_size(limits.max_write_buf);
            }
            if let Some(proto) = subproto_str {
                upgrade = upgrade.protocols([proto]);
            }

            let (socket_tx, socket_rx) = oneshot::channel::<WebSocket>();
            let wake = Arc::clone(&self.wake_bridge);
            let mut response = upgrade
                .on_upgrade(move |socket| async move {
                    let _ = socket_tx.send(socket);
                    wake.wake();
                })
                .into_response();

            for (name, value) in extra_headers {
                if let Some(name) = name {
                    response.headers_mut().append(name, value);
                }
            }

            guard.socket_rx = Some(socket_rx);
            guard.accepted = true;
            self.committed.store(true, Ordering::Release);
            Ok((head_tx, response))
        });

        match committed {
            Ok((head_tx, response)) => {
                let _ = head_tx.send(CommittedResponse::Native(response));
                AsgiStatus::Ok
            }
            Err(status) => status,
        }
    }

    fn send_frame_impl<F>(&self, is_text: bool, make_bytes: F) -> AsgiStatus
    where
        F: FnOnce() -> Result<Bytes, AsgiStatus>,
    {
        let status = self.state.with(|guard| {
            if !guard.accepted || guard.closed {
                return AsgiStatus::Protocol;
            }
            if self.peer_disconnected.load(Ordering::Acquire) {
                return AsgiStatus::Disconnected;
            }
            // Apply backpressure BEFORE consuming Mojo's bytes while waiting for upgrade or previous flush!
            if guard.socket.is_none() || guard.pending_outbound.is_some() || guard.outbound_flushing
            {
                guard.mojo_wants_send = true;
                return AsgiStatus::Pending;
            }

            let bytes = match make_bytes() {
                Ok(b) => b,
                Err(status) => return status,
            };
            let message = if is_text {
                let Ok(utf8) = Utf8Bytes::try_from(bytes) else {
                    return AsgiStatus::Invalid;
                };
                Message::Text(utf8)
            } else {
                Message::Binary(bytes)
            };
            guard.pending_outbound = Some(message);
            AsgiStatus::Ok
        });
        if status == AsgiStatus::Ok {
            self.wake_bridge.wake_external();
        }
        status
    }

    pub fn send_ws_frame_owned(&self, is_text: bool, raw: AsgiMojoOwnedBytes) -> AsgiStatus {
        self.send_frame_impl(is_text, || mojo_owned_to_bytes(raw))
    }

    /// # Safety
    /// Caller guarantees `static_bytes` points to `'static` immutable memory.
    pub unsafe fn send_ws_frame_static(
        &self,
        is_text: bool,
        static_bytes: AsgiSlice,
    ) -> AsgiStatus {
        self.send_frame_impl(is_text, || unsafe { mojo_static_to_bytes(static_bytes) })
    }

    /// # Safety
    /// Caller transfers ownership of `foreign_bytes.lease_handle` only when `Ok` is returned.
    pub unsafe fn send_ws_frame_foreign(
        &self,
        is_text: bool,
        foreign_bytes: AsgiForeignBytes,
    ) -> AsgiStatus {
        self.send_frame_impl(is_text, || unsafe { take_foreign_bytes(foreign_bytes) })
    }

    /// Close (or deny before `accept`) the WebSocket session.
    pub fn send_ws_close(&self, code: u16, reason: AsgiSlice) -> AsgiStatus {
        // SAFETY: slice pointer is valid for the synchronous FFI call duration.
        let Some(reason_bytes) = (unsafe { reason.as_bytes() }) else {
            return AsgiStatus::Invalid;
        };
        let Ok(reason_str) = core::str::from_utf8(reason_bytes) else {
            return AsgiStatus::Invalid;
        };

        let (status, should_wake) = self.state.with(|guard| {
            if guard.closed {
                return (AsgiStatus::Protocol, false);
            }
            // Denial before `websocket.accept`: send HTTP 403 Forbidden per ASGI 3.0.
            if !guard.accepted {
                guard.closed = true;
                self.committed.store(true, Ordering::Release);
                guard.upgrade = None;
                guard.ws_options = None;
                guard.socket_frame = None;
                if let Some(head_tx) = guard.head_tx.take() {
                    let mut resp = http::Response::new(Body::empty());
                    *resp.status_mut() = StatusCode::FORBIDDEN;
                    resp.headers_mut().insert(
                        http::header::CONNECTION,
                        http::HeaderValue::from_static("close"),
                    );
                    let _ = head_tx.send(CommittedResponse::Native(resp));
                }
                return (AsgiStatus::Ok, false);
            }

            if guard.pending_outbound.is_some() || guard.outbound_flushing {
                guard.mojo_wants_send = true;
                return (AsgiStatus::Pending, false);
            }

            let close_code = if code == 0 { close_code::NORMAL } else { code };
            guard.pending_outbound = Some(Message::Close(Some(CloseFrame {
                code: close_code,
                reason: Utf8Bytes::from(reason_str.to_owned()),
            })));
            guard.close_after_flush = true;
            guard.closed = true;
            self.committed.store(true, Ordering::Release);
            (AsgiStatus::Ok, true)
        });
        if should_wake {
            self.wake_bridge.wake_external();
        }
        status
    }

    #[allow(clippy::too_many_lines)]
    pub fn poll_transport(&self, cx: &mut Context<'_>) -> bool {
        self.state.with(|guard| {
            let mut changed = false;

            // 1. Poll upgrade completion if accepted and place the live `WebSocket` into its
            //    pre-reserved `REGION_WEBSOCKET` pinned frame (zero global-heap `Box::pin`).
            if guard.socket.is_none()
                && let Some(rx) = guard.socket_rx.as_mut()
            {
                match Pin::new(rx).poll(cx) {
                    Poll::Ready(Ok(sock)) => {
                        guard.socket_rx = None;
                        if let Some(frame) = guard.socket_frame.take() {
                            guard.socket = Some(frame.initialize(sock));
                            guard.mojo_wants_send = false;
                            changed = true;
                        } else {
                            self.peer_disconnected.store(true, Ordering::Release);
                            if guard.mojo_wants_receive && !guard.disconnect_delivered {
                                guard.pending_inbound =
                                    Some(WsInbound::Disconnect(close_code::ABNORMAL, Bytes::new()));
                                guard.mojo_wants_receive = false;
                            }
                            return true;
                        }
                    }
                    Poll::Ready(Err(_)) => {
                        guard.socket_rx = None;
                        guard.socket_frame = None;
                        self.peer_disconnected.store(true, Ordering::Release);
                        if guard.mojo_wants_receive && !guard.disconnect_delivered {
                            guard.pending_inbound =
                                Some(WsInbound::Disconnect(close_code::ABNORMAL, Bytes::new()));
                            guard.mojo_wants_receive = false;
                        }
                        return true;
                    }
                    Poll::Pending => {
                        return false;
                    }
                }
            }

            // 2. Drive outbound Sink (start_send + poll_flush) via split struct borrows.
            let state = &mut *guard;
            if state.pending_outbound.is_some() || state.outbound_flushing {
                let pending_msg = state.pending_outbound.take();
                let close_after = state.close_after_flush;
                let mut drop_socket = false;
                if let Some(sock) = state.socket.as_mut() {
                    if let Some(msg) = pending_msg {
                        match sock.as_pin_mut().poll_ready(cx) {
                            Poll::Ready(Ok(())) => {
                                if sock.as_pin_mut().start_send(msg).is_err() {
                                    self.peer_disconnected.store(true, Ordering::Release);
                                    drop_socket = true;
                                } else {
                                    state.outbound_flushing = true;
                                }
                            }
                            Poll::Ready(Err(_)) => {
                                self.peer_disconnected.store(true, Ordering::Release);
                                drop_socket = true;
                            }
                            Poll::Pending => {
                                state.pending_outbound = Some(msg);
                            }
                        }
                    }
                    if !drop_socket && state.outbound_flushing {
                        match sock.as_pin_mut().poll_flush(cx) {
                            Poll::Ready(Ok(())) => {
                                state.outbound_flushing = false;
                                if state.mojo_wants_send {
                                    state.mojo_wants_send = false;
                                    changed = true;
                                }
                                if close_after {
                                    drop_socket = true;
                                }
                            }
                            Poll::Ready(Err(_)) => {
                                state.outbound_flushing = false;
                                self.peer_disconnected.store(true, Ordering::Release);
                                drop_socket = true;
                            }
                            Poll::Pending => {}
                        }
                    }
                }
                if drop_socket {
                    state.socket = None;
                    return true;
                }
            }

            // 3. Drive inbound Stream ONLY when Mojo wants a message (pull backpressure!).
            if guard.mojo_wants_receive && guard.pending_inbound.is_none() {
                while let Some(sock) = guard.socket.as_mut() {
                    match sock.as_pin_mut().poll_next(cx) {
                        Poll::Pending => break,
                        Poll::Ready(None | Some(Err(_))) => {
                            guard.socket = None;
                            self.peer_disconnected.store(true, Ordering::Release);
                            guard.pending_inbound =
                                Some(WsInbound::Disconnect(close_code::ABNORMAL, Bytes::new()));
                            guard.mojo_wants_receive = false;
                            changed = true;
                            break;
                        }
                        Poll::Ready(Some(Ok(Message::Binary(bytes)))) => {
                            guard.pending_inbound = Some(WsInbound::Bytes(bytes));
                            guard.mojo_wants_receive = false;
                            changed = true;
                            break;
                        }
                        Poll::Ready(Some(Ok(Message::Text(utf8)))) => {
                            guard.pending_inbound = Some(WsInbound::Text(Bytes::from(utf8)));
                            guard.mojo_wants_receive = false;
                            changed = true;
                            break;
                        }
                        Poll::Ready(Some(Ok(Message::Close(frame)))) => {
                            let (code, reason) =
                                frame.map_or((close_code::STATUS, Bytes::new()), |f| {
                                    let reason_bytes = if f.reason.is_empty() {
                                        Bytes::new()
                                    } else {
                                        Bytes::from(f.reason)
                                    };
                                    (f.code, reason_bytes)
                                });
                            self.peer_disconnected.store(true, Ordering::Release);
                            guard.pending_inbound = Some(WsInbound::Disconnect(code, reason));
                            guard.mojo_wants_receive = false;
                            changed = true;
                            break;
                        }
                        Poll::Ready(Some(Ok(Message::Ping(_) | Message::Pong(_)))) => {
                            // Ping/Pong handled internally by tungstenite; continue pulling app frames.
                        }
                    }
                }
            }

            changed
        })
    }

    /// Initiate graceful RFC 6455 `1001 Going Away` shutdown when the ASGI host stops,
    /// delivering `websocket.disconnect` (1001) to Mojo so `host.drained()` never stalls
    /// on open browser WebSocket connections.
    pub fn request_server_shutdown(&self) {
        let should_wake = self.state.with(|guard| {
            if guard.closed {
                return false;
            }
            self.peer_disconnected.store(true, Ordering::Release);
            if guard.accepted {
                if guard.socket.is_some() {
                    if guard.pending_outbound.is_none() && !guard.outbound_flushing {
                        guard.pending_outbound = Some(Message::Close(Some(CloseFrame {
                            code: close_code::AWAY,
                            reason: Utf8Bytes::from_static("server shutting down"),
                        })));
                    }
                    guard.close_after_flush = true;
                } else {
                    guard.socket_rx = None;
                    guard.socket_frame = None;
                }
            }
            if !guard.disconnect_delivered && guard.pending_inbound.is_none() {
                guard.pending_inbound = Some(WsInbound::Disconnect(
                    close_code::AWAY,
                    Bytes::from_static(b"server shutting down"),
                ));
                guard.mojo_wants_receive = false;
            }
            true
        });
        if should_wake {
            self.wake_bridge.wake();
        }
    }

    pub fn on_mojo_finished(&self, _status: AsgiStatus) {
        self.state.with(|guard| {
            guard.upgrade = None;
            guard.ws_options = None;
            guard.socket_rx = None;
            guard.socket = None;
            guard.socket_frame = None;
            if let Some(head_tx) = guard.head_tx.take() {
                let mut resp = http::Response::new(Body::empty());
                *resp.status_mut() = StatusCode::FORBIDDEN;
                let _ = head_tx.send(CommittedResponse::Native(resp));
            }
        });
    }
}
