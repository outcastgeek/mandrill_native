//! ASGI 3.0 WebSocket bridge: catch-all Tower upgrade extractor (installed via untouched
//! `Server::configure_app`) + full-duplex `websocket.connect` / `accept` / `receive` / `send` / `close`.

use crate::abi::{
    ASGI_EVENT_WS_CONNECT, ASGI_EVENT_WS_DISCONNECT, ASGI_EVENT_WS_RECEIVE_BYTES,
    ASGI_EVENT_WS_RECEIVE_TEXT, AsgiForeignBytes, AsgiHeaderPair, AsgiHostCapacities,
    AsgiMojoOwnedBytes, AsgiReceiveEvent, AsgiSlice, AsgiStatus,
};
use crate::bytes_bridge::{
    BridgeAllocatorCache, mojo_owned_to_bytes, mojo_static_to_bytes, take_foreign_bytes,
};
use crate::http_bridge::parse_and_validate_headers;
use crate::wake_bridge::WakeBridge;
use axum::body::Body;
use axum::extract::FromRequestParts;
use axum::extract::ws::{CloseFrame, Message, Utf8Bytes, WebSocket, WebSocketUpgrade};
use axum::response::IntoResponse;
use bytes::Bytes;
use effect::memory::PreparedMemory;
use effect_server::OutputLimit;
use futures_core::Stream;
use futures_util::Sink;
use http::StatusCode;
use std::convert::Infallible;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use tokio::sync::oneshot;
use tower::{Layer, Service};

/// Request extension holding a lazily extracted `axum::extract::ws::WebSocketUpgrade`.
#[derive(Clone)]
pub struct AsgiUpgradeSlot(Arc<Mutex<Option<WebSocketUpgrade>>>);

impl AsgiUpgradeSlot {
    #[must_use]
    pub fn take(&self) -> Option<WebSocketUpgrade> {
        self.0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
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
                    .insert(AsgiUpgradeSlot(Arc::new(Mutex::new(Some(upgrade)))));
            }
            let req = http::Request::from_parts(parts, body);
            ready_inner.call(req).await
        }))
    }
}

/// Install the zero-boxing catch-all WebSocket upgrade extractor onto `axum::Router` via `Server::configure_app`.
/// Any path carrying valid RFC 6455 upgrade headers gets an `AsgiUpgradeSlot` extension.
pub fn install_catch_all_ws_extractor(router: axum::Router) -> axum::Router {
    router.layer(WsUpgradeLayer)
}

/// Bounded active WebSocket connection counter enforcing `AsgiHostCapacities::max_ws_connections`.
pub struct WsConnectionCounter {
    active: AtomicUsize,
    max: usize,
}

impl WsConnectionCounter {
    #[must_use]
    pub const fn new(max: usize) -> Self {
        Self {
            active: AtomicUsize::new(0),
            max,
        }
    }

    pub fn try_acquire(self: &Arc<Self>) -> Option<WsConnectionPermit> {
        let mut current = self.active.load(Ordering::Acquire);
        loop {
            if current >= self.max {
                return None;
            }
            match self.active.compare_exchange_weak(
                current,
                current + 1,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => {
                    return Some(WsConnectionPermit {
                        counter: Arc::clone(self),
                    });
                }
                Err(actual) => current = actual,
            }
        }
    }
}

/// RAII permit releasing one WebSocket connection slot on drop.
pub struct WsConnectionPermit {
    counter: Arc<WsConnectionCounter>,
}

impl Drop for WsConnectionPermit {
    fn drop(&mut self) {
        self.counter.active.fetch_sub(1, Ordering::AcqRel);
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
    head_tx: Option<oneshot::Sender<http::Response<Body>>>,
    socket_rx: Option<oneshot::Receiver<WebSocket>>,
    socket: Option<Pin<Box<WebSocket>>>,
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

/// Live ASGI 3.0 WebSocket invocation state.
pub struct WsInvocation {
    memory: Arc<PreparedMemory<'static>>,
    bridge_allocator: BridgeAllocatorCache,
    capacities: AsgiHostCapacities,
    wake_bridge: Arc<WakeBridge>,
    committed: AtomicBool,
    peer_disconnected: AtomicBool,
    _permit: WsConnectionPermit,
    state: Mutex<WsState>,
}

impl WsInvocation {
    #[must_use]
    pub const fn new(
        memory: Arc<PreparedMemory<'static>>,
        capacities: AsgiHostCapacities,
        upgrade: WebSocketUpgrade,
        head_tx: oneshot::Sender<http::Response<Body>>,
        wake_bridge: Arc<WakeBridge>,
        permit: WsConnectionPermit,
    ) -> Self {
        Self {
            memory,
            bridge_allocator: BridgeAllocatorCache::new(),
            capacities,
            wake_bridge,
            committed: AtomicBool::new(false),
            peer_disconnected: AtomicBool::new(false),
            _permit: permit,
            state: Mutex::new(WsState {
                upgrade: Some(upgrade),
                head_tx: Some(head_tx),
                socket_rx: None,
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
        }
    }

    #[must_use]
    pub fn is_committed(&self) -> bool {
        self.committed.load(Ordering::Acquire)
    }

    pub fn try_receive(&self, out_event: &mut AsgiReceiveEvent) -> AsgiStatus {
        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);

        if !guard.connect_delivered {
            guard.connect_delivered = true;
            drop(guard);
            *out_event = AsgiReceiveEvent {
                kind: ASGI_EVENT_WS_CONNECT,
                more_body: 0,
                close_code: 0,
                pad: 0,
                payload: AsgiForeignBytes::empty(),
            };
            return AsgiStatus::Ok;
        }

        let next_inbound = guard.pending_inbound.take();
        if let Some(msg) = next_inbound {
            match msg {
                WsInbound::Bytes(bytes) => {
                    drop(guard);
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
                    return AsgiStatus::Ok;
                }
                WsInbound::Text(bytes) => {
                    drop(guard);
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
                    return AsgiStatus::Ok;
                }
                WsInbound::Disconnect(code, reason) => {
                    guard.disconnect_delivered = true;
                    drop(guard);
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
                    return AsgiStatus::Ok;
                }
            }
        }

        if guard.disconnect_delivered || guard.closed {
            drop(guard);
            return AsgiStatus::Disconnected;
        }
        if self.peer_disconnected.load(Ordering::Acquire) {
            guard.disconnect_delivered = true;
            drop(guard);
            *out_event = AsgiReceiveEvent {
                kind: ASGI_EVENT_WS_DISCONNECT,
                more_body: 0,
                close_code: 1006,
                pad: 0,
                payload: AsgiForeignBytes::empty(),
            };
            return AsgiStatus::Ok;
        }

        guard.mojo_wants_receive = true;
        drop(guard);
        AsgiStatus::Pending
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

        let max_fields = usize::try_from(self.capacities.max_response_header_fields).unwrap_or(64);
        let max_bytes =
            usize::try_from(self.capacities.max_response_header_bytes).unwrap_or(16_384);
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

        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if guard.accepted || guard.closed {
            return AsgiStatus::Protocol;
        }
        let Some(mut upgrade) = guard.upgrade.take() else {
            return AsgiStatus::Protocol;
        };
        let Some(head_tx) = guard.head_tx.take() else {
            return AsgiStatus::Protocol;
        };

        upgrade = upgrade
            .max_message_size(
                usize::try_from(self.capacities.ws_max_message_bytes.max(1024)).unwrap_or(65_536),
            )
            .max_frame_size(
                usize::try_from(self.capacities.ws_max_frame_bytes.max(1024)).unwrap_or(65_536),
            )
            .read_buffer_size(
                usize::try_from(self.capacities.ws_read_buffer_bytes.max(1024)).unwrap_or(16_384),
            )
            .write_buffer_size(
                usize::try_from(self.capacities.ws_write_buffer_bytes.max(1024)).unwrap_or(16_384),
            )
            .max_write_buffer_size(
                usize::try_from(self.capacities.ws_max_write_buffer_bytes.max(4096))
                    .unwrap_or(65_536),
            );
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
        drop(guard);

        let _ = head_tx.send(response);
        AsgiStatus::Ok
    }

    fn send_frame_impl<F>(&self, is_text: bool, make_bytes: F) -> AsgiStatus
    where
        F: FnOnce() -> Result<Bytes, AsgiStatus>,
    {
        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !guard.accepted || guard.closed {
            return AsgiStatus::Protocol;
        }
        if self.peer_disconnected.load(Ordering::Acquire) {
            return AsgiStatus::Disconnected;
        }
        // Apply backpressure BEFORE consuming Mojo's bytes while waiting for upgrade or previous flush!
        if guard.socket.is_none() || guard.pending_outbound.is_some() || guard.outbound_flushing {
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
        drop(guard);
        self.wake_bridge.wake_external();
        AsgiStatus::Ok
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

        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if guard.closed {
            return AsgiStatus::Protocol;
        }
        // Denial before `websocket.accept`: send HTTP 403 Forbidden per ASGI 3.0.
        if !guard.accepted {
            guard.closed = true;
            self.committed.store(true, Ordering::Release);
            guard.upgrade = None;
            if let Some(head_tx) = guard.head_tx.take() {
                let mut resp = http::Response::new(Body::empty());
                *resp.status_mut() = StatusCode::FORBIDDEN;
                resp.headers_mut().insert(
                    http::header::CONNECTION,
                    http::HeaderValue::from_static("close"),
                );
                let _ = head_tx.send(resp);
            }
            return AsgiStatus::Ok;
        }

        if guard.pending_outbound.is_some() || guard.outbound_flushing {
            guard.mojo_wants_send = true;
            return AsgiStatus::Pending;
        }

        let close_code = if code == 0 { 1000 } else { code };
        guard.pending_outbound = Some(Message::Close(Some(CloseFrame {
            code: close_code,
            reason: Utf8Bytes::from(reason_str.to_owned()),
        })));
        guard.close_after_flush = true;
        guard.closed = true;
        self.committed.store(true, Ordering::Release);
        drop(guard);
        self.wake_bridge.wake_external();
        AsgiStatus::Ok
    }

    #[allow(clippy::too_many_lines)]
    pub fn poll_transport(&self, cx: &mut Context<'_>) -> bool {
        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut changed = false;

        // 1. Poll upgrade completion if accepted and awaiting WebSocket ownership.
        if guard.socket.is_none()
            && let Some(rx) = guard.socket_rx.as_mut()
        {
            match Pin::new(rx).poll(cx) {
                Poll::Ready(Ok(sock)) => {
                    guard.socket = Some(Box::pin(sock));
                    guard.socket_rx = None;
                    guard.mojo_wants_send = false;
                    changed = true;
                }
                Poll::Ready(Err(_)) => {
                    guard.socket_rx = None;
                    self.peer_disconnected.store(true, Ordering::Release);
                    if guard.mojo_wants_receive && !guard.disconnect_delivered {
                        guard.pending_inbound = Some(WsInbound::Disconnect(1006, Bytes::new()));
                        guard.mojo_wants_receive = false;
                    }
                    drop(guard);
                    return true;
                }
                Poll::Pending => {
                    drop(guard);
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
                    match sock.as_mut().poll_ready(cx) {
                        Poll::Ready(Ok(())) => {
                            if sock.as_mut().start_send(msg).is_err() {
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
                    match sock.as_mut().poll_flush(cx) {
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
                drop(guard);
                return true;
            }
        }

        // 3. Drive inbound Stream ONLY when Mojo wants a message (pull backpressure!).
        if guard.mojo_wants_receive && guard.pending_inbound.is_none() {
            while let Some(sock) = guard.socket.as_mut() {
                match sock.as_mut().poll_next(cx) {
                    Poll::Pending => break,
                    Poll::Ready(None | Some(Err(_))) => {
                        guard.socket = None;
                        self.peer_disconnected.store(true, Ordering::Release);
                        guard.pending_inbound = Some(WsInbound::Disconnect(1006, Bytes::new()));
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
                        let (code, reason) = frame.map_or((1005, Bytes::new()), |f| {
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

        drop(guard);
        changed
    }

    pub fn on_mojo_finished(&self, _status: AsgiStatus) {
        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        guard.upgrade = None;
        guard.socket_rx = None;
        guard.socket = None;
        if let Some(head_tx) = guard.head_tx.take() {
            let mut resp = http::Response::new(Body::empty());
            *resp.status_mut() = StatusCode::FORBIDDEN;
            let _ = head_tx.send(resp);
        }
    }
}
