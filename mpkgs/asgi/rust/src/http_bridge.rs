//! ASGI 3.0 HTTP bridge and unified `AsgiInvocation` dispatch handle.
//!
//! Provides zero-copy scope projection, streaming pull-driven request body, bounded
//! backpressure response channel, trailers, automatic HEAD suppression, and atomic
//! single-shot response fast-path.

use crate::abi::{
    ASGI_EVENT_HTTP_DISCONNECT, ASGI_EVENT_HTTP_REQUEST, ASGI_SCOPE_HTTP,
    AsgiExtensionEntry, AsgiForeignBytes, AsgiHeaderPair, AsgiHostCapacities, AsgiMojoOwnedBytes,
    AsgiReceiveEvent, AsgiScopeHeaderView, AsgiSlice, AsgiStatus,
};
use crate::bytes_bridge::{
    lease_foreign_bytes, mojo_owned_to_bytes, mojo_static_to_bytes, take_foreign_bytes,
};
use crate::driver_future::AsgiInvocationDriver;
use crate::extension_hooks::OwnedExtensionEntry;
use crate::lifespan_bridge::LifespanInvocation;
use crate::wake_bridge::WakeBridge;
use crate::ws_bridge::WsInvocation;
use axum::body::Body;
use bytes::Bytes;
use effect::memory::PreparedMemory;
use effect_server::{OutputLimit, Request, check_output_headers};
use http::{HeaderMap, HeaderName, HeaderValue, Method, StatusCode, Version};
use http_body::{Body as HttpBody, Frame};
use percent_encoding::percent_decode;
use std::collections::VecDeque;
use std::ffi::c_void;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use tokio::sync::{mpsc, oneshot};

/// Immutable request/connection scope metadata projected zero-copy into Mojo `AsgiScope`.
pub struct ScopeMetadata {
    pub kind: u8,
    pub http_version_code: u8,
    pub is_tls: u8,
    pub client_port: u16,
    pub server_port: u16,
    pub method: Vec<u8>,
    pub scheme: Vec<u8>,
    pub path: Vec<u8>,
    pub raw_path: Vec<u8>,
    pub root_path: Vec<u8>,
    pub query_string: Vec<u8>,
    pub client_host: Vec<u8>,
    pub server_host: Vec<u8>,
    pub headers: Vec<(Vec<u8>, Vec<u8>)>,
    pub extensions: Vec<OwnedExtensionEntry>,
}

impl ScopeMetadata {
    /// Project an incoming HTTP or WebSocket `effect_server::Request` into ASGI 3.0 scope metadata.
    #[must_use]
    pub fn from_request(
        kind: u8,
        request: &Request,
        server_addr: SocketAddr,
        extensions: Vec<OwnedExtensionEntry>,
    ) -> Self {
        let http_version_code = match request.version() {
            Version::HTTP_10 => 10,
            Version::HTTP_2 => 20,
            Version::HTTP_3 => 30,
            _ => 11,
        };
        let raw_path_bytes = request.uri().path().as_bytes();
        let decoded_path = percent_decode(raw_path_bytes).decode_utf8_lossy().into_owned();
        let query_bytes = request
            .uri()
            .query()
            .map_or_else(Vec::new, |q| q.as_bytes().to_vec());
        let peer = request.with_extensions(|ext| ext.get::<SocketAddr>().copied());
        let (client_host, client_port) = peer.map_or_else(
            || (Vec::new(), 0),
            |addr| (addr.ip().to_string().into_bytes(), addr.port()),
        );
        let server_host = server_addr.ip().to_string().into_bytes();
        let server_port = server_addr.port();

        let scheme = if kind == ASGI_SCOPE_HTTP {
            b"http".to_vec()
        } else {
            b"ws".to_vec()
        };
        let method = if kind == ASGI_SCOPE_HTTP {
            request.method().as_str().as_bytes().to_vec()
        } else {
            Vec::new()
        };

        let mut headers = Vec::with_capacity(request.headers().len());
        for (name, value) in request.headers() {
            headers.push((name.as_str().as_bytes().to_vec(), value.as_bytes().to_vec()));
        }

        Self {
            kind,
            http_version_code,
            is_tls: 0,
            client_port,
            server_port,
            method,
            scheme,
            path: decoded_path.into_bytes(),
            raw_path: raw_path_bytes.to_vec(),
            root_path: Vec::new(),
            query_string: query_bytes,
            client_host,
            server_host,
            headers,
            extensions,
        }
    }

    /// Empty scope metadata for ASGI 3.0 `lifespan`.
    #[must_use]
    pub const fn lifespan() -> Self {
        Self {
            kind: crate::abi::ASGI_SCOPE_LIFESPAN,
            http_version_code: 0,
            is_tls: 0,
            client_port: 0,
            server_port: 0,
            method: Vec::new(),
            scheme: Vec::new(),
            path: Vec::new(),
            raw_path: Vec::new(),
            root_path: Vec::new(),
            query_string: Vec::new(),
            client_host: Vec::new(),
            server_host: Vec::new(),
            headers: Vec::new(),
            extensions: Vec::new(),
        }
    }

    #[must_use]
    pub fn header_view(&self) -> AsgiScopeHeaderView {
        AsgiScopeHeaderView {
            kind: self.kind,
            http_version_code: self.http_version_code,
            is_tls: self.is_tls,
            pad: 0,
            client_port: self.client_port,
            server_port: self.server_port,
            method: AsgiSlice::from_bytes(&self.method),
            scheme: AsgiSlice::from_bytes(&self.scheme),
            path: AsgiSlice::from_bytes(&self.path),
            raw_path: AsgiSlice::from_bytes(&self.raw_path),
            root_path: AsgiSlice::from_bytes(&self.root_path),
            query_string: AsgiSlice::from_bytes(&self.query_string),
            client_host: AsgiSlice::from_bytes(&self.client_host),
            server_host: AsgiSlice::from_bytes(&self.server_host),
            header_count: self.headers.len(),
            extension_count: self.extensions.len(),
        }
    }

    #[must_use]
    pub fn header_at(&self, idx: usize) -> Option<AsgiHeaderPair> {
        self.headers.get(idx).map(|(name, value)| AsgiHeaderPair {
            name: AsgiSlice::from_bytes(name),
            value: AsgiSlice::from_bytes(value),
        })
    }

    #[must_use]
    pub fn extension_find(&self, extension_id: u64) -> Option<AsgiExtensionEntry> {
        self.extensions
            .iter()
            .find(|entry| entry.extension_id == extension_id)
            .map(OwnedExtensionEntry::as_abi)
    }
}

/// Custom streaming response body pulling frames from a bounded channel and waking
/// `WakeBridge` whenever capacity opens up or when the client drops the stream early.
struct AsgiResponseBody {
    rx: mpsc::Receiver<Result<Frame<Bytes>, std::io::Error>>,
    wake_bridge: Arc<WakeBridge>,
    peer_disconnected: Arc<AtomicBool>,
    finished: bool,
}

impl HttpBody for AsgiResponseBody {
    type Data = Bytes;
    type Error = std::io::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
        match self.rx.poll_recv(cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(Some(frame)) => {
                // Freed a bounded channel slot — wake Mojo producer if backpressured.
                self.wake_bridge.wake();
                Poll::Ready(Some(frame))
            }
            Poll::Ready(None) => {
                self.finished = true;
                self.wake_bridge.wake();
                Poll::Ready(None)
            }
        }
    }
}

impl Drop for AsgiResponseBody {
    fn drop(&mut self) {
        if !self.finished {
            self.peer_disconnected.store(true, Ordering::Release);
        }
        self.rx.close();
        self.wake_bridge.wake();
    }
}

/// Parse and validate response headers against the consumer's `AsgiHostCapacities`
/// using untouched `effect_server::check_output_headers`.
///
/// # Errors
/// Returns `AsgiStatus::Invalid` for malformed names/values or `AsgiStatus::OutputLimit`
/// when exceeding `max_fields` or `max_bytes`.
///
/// # Safety
/// `headers_ptr` must be valid for `header_count` readable `AsgiHeaderPair` items when `header_count > 0`.
pub unsafe fn parse_and_validate_headers(
    headers_ptr: *const AsgiHeaderPair,
    header_count: usize,
    max_fields: usize,
    max_bytes: usize,
    field_err: OutputLimit,
    byte_err: OutputLimit,
) -> Result<HeaderMap, AsgiStatus> {
    if header_count > 0 && headers_ptr.is_null() {
        return Err(AsgiStatus::Invalid);
    }
    if header_count > max_fields {
        return Err(AsgiStatus::OutputLimit);
    }
    let mut map = HeaderMap::with_capacity(header_count);
    let pairs = if header_count == 0 {
        &[][..]
    } else {
        // SAFETY: caller passed `header_count` contiguous `AsgiHeaderPair` entries.
        unsafe { core::slice::from_raw_parts(headers_ptr, header_count) }
    };
    for pair in pairs {
        // SAFETY: slice pointers are valid for the synchronous FFI call duration.
        let name_bytes = unsafe { pair.name.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
        let value_bytes = unsafe { pair.value.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
        let name = HeaderName::from_bytes(name_bytes).map_err(|_| AsgiStatus::Invalid)?;
        let value = HeaderValue::from_bytes(value_bytes).map_err(|_| AsgiStatus::Invalid)?;
        map.append(name, value);
    }
    check_output_headers(&map, max_fields, max_bytes, field_err, byte_err)
        .map_err(|_| AsgiStatus::OutputLimit)?;
    Ok(map)
}

#[must_use]
const fn is_bodyless_status(status: StatusCode) -> bool {
    let code = status.as_u16();
    (code >= 100 && code < 200) || code == 204 || code == 304
}

#[allow(clippy::struct_excessive_bools)]
struct HttpState {
    inbound_body: Option<Pin<Box<Body>>>,
    inbound_queue: VecDeque<(Bytes, bool)>,
    inbound_eof: bool,
    inbound_eof_delivered: bool,
    mojo_wants_receive: bool,
    disconnect_delivered: bool,
    head_tx: Option<oneshot::Sender<http::Response<Body>>>,
    body_tx: Option<mpsc::Sender<Result<Frame<Bytes>, std::io::Error>>>,
    committed: bool,
    body_finished: bool,
    trailers_declared: bool,
    trailers_finished: bool,
    response_status_bodyless: bool,
}

/// Live ASGI 3.0 HTTP invocation state shared between `MojoEffectFuture` and C-ABI calls.
pub struct HttpInvocation {
    memory: Arc<PreparedMemory<'static>>,
    capacities: AsgiHostCapacities,
    is_head_request: bool,
    wake_bridge: Arc<WakeBridge>,
    peer_disconnected: Arc<AtomicBool>,
    state: Mutex<HttpState>,
}

impl HttpInvocation {
    #[must_use]
    pub fn new(
        memory: Arc<PreparedMemory<'static>>,
        capacities: AsgiHostCapacities,
        method: &Method,
        inbound_body: Body,
        head_tx: oneshot::Sender<http::Response<Body>>,
        wake_bridge: Arc<WakeBridge>,
    ) -> Self {
        Self {
            memory,
            capacities,
            is_head_request: *method == Method::HEAD,
            wake_bridge,
            peer_disconnected: Arc::new(AtomicBool::new(false)),
            state: Mutex::new(HttpState {
                inbound_body: Some(Box::pin(inbound_body)),
                inbound_queue: VecDeque::new(),
                inbound_eof: false,
                inbound_eof_delivered: false,
                mojo_wants_receive: false,
                disconnect_delivered: false,
                head_tx: Some(head_tx),
                body_tx: None,
                committed: false,
                body_finished: false,
                trailers_declared: false,
                trailers_finished: false,
                response_status_bodyless: false,
            }),
        }
    }

    #[must_use]
    pub fn is_committed(&self) -> bool {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .committed
    }

    pub fn mark_disconnected(&self) {
        self.peer_disconnected.store(true, Ordering::Release);
        self.wake_bridge.wake();
    }

    /// Non-blocking pull of the next ASGI HTTP event (`http.request` or `http.disconnect`).
    pub fn try_receive(&self, out_event: &mut AsgiReceiveEvent) -> AsgiStatus {
        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);

        let next_chunk = guard.inbound_queue.pop_front();
        if let Some((chunk, more_body)) = next_chunk {
            if !more_body {
                guard.inbound_eof_delivered = true;
            }
            drop(guard);
            let foreign = match lease_foreign_bytes(&self.memory, chunk) {
                Ok(f) => f,
                Err(status) => return status,
            };
            *out_event = AsgiReceiveEvent {
                kind: ASGI_EVENT_HTTP_REQUEST,
                more_body: u8::from(more_body),
                close_code: 0,
                pad: 0,
                payload: foreign,
            };
            return AsgiStatus::Ok;
        }

        if self.peer_disconnected.load(Ordering::Acquire) {
            if !guard.disconnect_delivered {
                guard.disconnect_delivered = true;
                *out_event = AsgiReceiveEvent {
                    kind: ASGI_EVENT_HTTP_DISCONNECT,
                    more_body: 0,
                    close_code: 0,
                    pad: 0,
                    payload: AsgiForeignBytes::empty(),
                };
                return AsgiStatus::Ok;
            }
            return AsgiStatus::Disconnected;
        }

        guard.mojo_wants_receive = true;
        drop(guard);
        *out_event = AsgiReceiveEvent::default();
        AsgiStatus::Pending
    }

    /// Send `http.response.start`, immediately handing the response head to `effect_server`.
    ///
    /// # Safety
    /// `headers_ptr` must be valid for `header_count` readable entries when `header_count > 0`.
    pub unsafe fn send_http_start(
        &self,
        status_code: u16,
        headers_ptr: *const AsgiHeaderPair,
        header_count: usize,
        has_trailers: bool,
    ) -> AsgiStatus {
        let Ok(status) = StatusCode::from_u16(status_code) else {
            return AsgiStatus::Protocol;
        };
        let bodyless = is_bodyless_status(status);
        if bodyless && has_trailers {
            return AsgiStatus::Protocol;
        }
        let max_fields = usize::try_from(self.capacities.max_response_header_fields).unwrap_or(64);
        let max_bytes =
            usize::try_from(self.capacities.max_response_header_bytes).unwrap_or(16_384);
        let headers = match unsafe {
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
        if guard.committed {
            return AsgiStatus::Protocol;
        }
        let Some(head_tx) = guard.head_tx.take() else {
            return AsgiStatus::Protocol;
        };

        let frames_cap = usize::try_from(self.capacities.body_frames_per_request.max(1)).unwrap_or(1);
        let response_body = if self.is_head_request || bodyless {
            guard.body_tx = None;
            Body::empty()
        } else {
            let (tx, rx) = mpsc::channel(frames_cap);
            guard.body_tx = Some(tx);
            Body::new(AsgiResponseBody {
                rx,
                wake_bridge: Arc::clone(&self.wake_bridge),
                peer_disconnected: Arc::clone(&self.peer_disconnected),
                finished: false,
            })
        };

        let mut response = http::Response::new(response_body);
        *response.status_mut() = status;
        *response.headers_mut() = headers;

        guard.committed = true;
        guard.trailers_declared = has_trailers;
        guard.response_status_bodyless = bodyless;
        if bodyless {
            guard.body_finished = true;
            guard.trailers_finished = true;
        }
        drop(guard);

        let _ = head_tx.send(response);
        AsgiStatus::Ok
    }

    /// Reserve a bounded channel permit before taking ownership of Mojo's body bytes, guaranteeing
    /// zero-copy backpressure without leaking or double-releasing on `ASGI_PENDING`.
    fn send_body_impl<F>(&self, more_body: bool, make_bytes: F) -> AsgiStatus
    where
        F: FnOnce() -> Result<Bytes, AsgiStatus>,
    {
        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !guard.committed || guard.body_finished {
            return AsgiStatus::Protocol;
        }
        if self.peer_disconnected.load(Ordering::Acquire) {
            guard.body_tx = None;
            return AsgiStatus::Disconnected;
        }

        // For HEAD requests or bodyless status codes, consume/release caller bytes cleanly without sending.
        if self.is_head_request || guard.response_status_bodyless {
            let bytes = match make_bytes() {
                Ok(b) => b,
                Err(status) => return status,
            };
            if guard.response_status_bodyless && !bytes.is_empty() {
                return AsgiStatus::Protocol;
            }
            drop(bytes);
            if !more_body {
                guard.body_finished = true;
                if !guard.trailers_declared {
                    guard.trailers_finished = true;
                }
            }
            return AsgiStatus::Ok;
        }

        let Some(tx) = guard.body_tx.clone() else {
            return AsgiStatus::Disconnected;
        };

        // Check bounded channel permit BEFORE consuming caller's bytes!
        let permit = match tx.try_reserve() {
            Ok(permit) => permit,
            Err(mpsc::error::TrySendError::Full(())) => return AsgiStatus::Pending,
            Err(mpsc::error::TrySendError::Closed(())) => {
                self.peer_disconnected.store(true, Ordering::Release);
                guard.body_tx = None;
                return AsgiStatus::Disconnected;
            }
        };

        let bytes = match make_bytes() {
            Ok(b) => b,
            Err(status) => {
                drop(permit);
                return status;
            }
        };

        if bytes.is_empty() {
            drop(permit);
        } else {
            permit.send(Ok(Frame::data(bytes)));
        }

        if !more_body {
            guard.body_finished = true;
            if !guard.trailers_declared {
                guard.trailers_finished = true;
                // Closing body_tx signals clean EOF to Hyper!
                guard.body_tx = None;
            }
        }
        AsgiStatus::Ok
    }

    pub fn send_http_body_owned(&self, raw: AsgiMojoOwnedBytes, more_body: bool) -> AsgiStatus {
        self.send_body_impl(more_body, || mojo_owned_to_bytes(raw))
    }

    /// # Safety
    /// Caller guarantees `static_bytes` points to `'static` immutable memory.
    pub unsafe fn send_http_body_static(&self, static_bytes: AsgiSlice, more_body: bool) -> AsgiStatus {
        self.send_body_impl(more_body, || unsafe { mojo_static_to_bytes(static_bytes) })
    }

    /// # Safety
    /// Caller transfers ownership of `foreign_bytes.lease_handle` only when `Ok` is returned.
    pub unsafe fn send_http_body_foreign(
        &self,
        foreign_bytes: AsgiForeignBytes,
        more_body: bool,
    ) -> AsgiStatus {
        self.send_body_impl(more_body, || unsafe { take_foreign_bytes(foreign_bytes) })
    }

    /// Send HTTP trailers after `more_body == false` when `has_trailers == true` was declared.
    ///
    /// # Safety
    /// `headers_ptr` must be valid for `header_count` readable entries when `header_count > 0`.
    pub unsafe fn send_http_trailers(
        &self,
        headers_ptr: *const AsgiHeaderPair,
        header_count: usize,
        more_trailers: bool,
    ) -> AsgiStatus {
        let max_fields = usize::try_from(self.capacities.max_response_header_fields).unwrap_or(64);
        let max_bytes =
            usize::try_from(self.capacities.max_response_header_bytes).unwrap_or(16_384);
        let trailers = match unsafe {
            parse_and_validate_headers(
                headers_ptr,
                header_count,
                max_fields,
                max_bytes,
                OutputLimit::TrailerFields,
                OutputLimit::TrailerBytes,
            )
        } {
            Ok(t) => t,
            Err(status) => return status,
        };

        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !guard.committed
            || !guard.trailers_declared
            || !guard.body_finished
            || guard.trailers_finished
        {
            return AsgiStatus::Protocol;
        }
        if self.is_head_request {
            if !more_trailers {
                guard.trailers_finished = true;
            }
            return AsgiStatus::Ok;
        }
        let Some(tx) = guard.body_tx.clone() else {
            return AsgiStatus::Disconnected;
        };
        let permit = match tx.try_reserve() {
            Ok(permit) => permit,
            Err(mpsc::error::TrySendError::Full(())) => return AsgiStatus::Pending,
            Err(mpsc::error::TrySendError::Closed(())) => {
                self.peer_disconnected.store(true, Ordering::Release);
                guard.body_tx = None;
                return AsgiStatus::Disconnected;
            }
        };
        if trailers.is_empty() {
            drop(permit);
        } else {
            permit.send(Ok(Frame::trailers(trailers)));
        }
        if !more_trailers {
            guard.trailers_finished = true;
            guard.body_tx = None;
        }
        AsgiStatus::Ok
    }

    /// Atomic single-shot fast-path: commits status, validated headers, and complete zero-copy
    /// body in ONE FFI call with zero streaming channel overhead.
    fn send_complete_impl<F>(
        &self,
        status_code: u16,
        headers_ptr: *const AsgiHeaderPair,
        header_count: usize,
        make_bytes: F,
    ) -> AsgiStatus
    where
        F: FnOnce() -> Result<Bytes, AsgiStatus>,
    {
        let Ok(status) = StatusCode::from_u16(status_code) else {
            let _ = make_bytes();
            return AsgiStatus::Protocol;
        };
        let bodyless = is_bodyless_status(status);
        let bytes = match make_bytes() {
            Ok(b) => b,
            Err(st) => return st,
        };
        if bodyless && !bytes.is_empty() {
            return AsgiStatus::Protocol;
        }
        let max_fields = usize::try_from(self.capacities.max_response_header_fields).unwrap_or(64);
        let max_bytes =
            usize::try_from(self.capacities.max_response_header_bytes).unwrap_or(16_384);
        let headers = match unsafe {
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
            Err(st) => return st,
        };

        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if guard.committed {
            return AsgiStatus::Protocol;
        }
        let Some(head_tx) = guard.head_tx.take() else {
            return AsgiStatus::Protocol;
        };

        let body = if self.is_head_request || bodyless || bytes.is_empty() {
            Body::empty()
        } else {
            Body::from(bytes)
        };
        let mut response = http::Response::new(body);
        *response.status_mut() = status;
        *response.headers_mut() = headers;

        guard.committed = true;
        guard.body_finished = true;
        guard.trailers_finished = true;
        guard.response_status_bodyless = bodyless;
        drop(guard);

        let _ = head_tx.send(response);
        AsgiStatus::Ok
    }

    /// Send an atomic complete HTTP response from Mojo-owned zero-copy bytes.
    ///
    /// # Safety
    /// `headers_ptr` must be valid for `header_count` readable entries when `header_count > 0`.
    pub unsafe fn send_http_complete_owned(
        &self,
        status_code: u16,
        headers_ptr: *const AsgiHeaderPair,
        header_count: usize,
        raw: AsgiMojoOwnedBytes,
    ) -> AsgiStatus {
        self.send_complete_impl(status_code, headers_ptr, header_count, || {
            mojo_owned_to_bytes(raw)
        })
    }

    /// # Safety
    /// Caller guarantees `static_bytes` points to `'static` immutable memory.
    pub unsafe fn send_http_complete_static(
        &self,
        status_code: u16,
        headers_ptr: *const AsgiHeaderPair,
        header_count: usize,
        static_bytes: AsgiSlice,
    ) -> AsgiStatus {
        self.send_complete_impl(status_code, headers_ptr, header_count, || unsafe {
            mojo_static_to_bytes(static_bytes)
        })
    }

    pub fn poll_transport(&self, cx: &mut Context<'_>) -> bool {
        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if self.peer_disconnected.load(Ordering::Acquire) {
            let wake = guard.mojo_wants_receive && !guard.disconnect_delivered;
            if wake {
                guard.mojo_wants_receive = false;
            }
            drop(guard);
            return wake;
        }

        if !guard.mojo_wants_receive || !guard.inbound_queue.is_empty() || guard.inbound_eof {
            return false;
        }

        let max_chunk =
            usize::try_from(self.capacities.max_body_chunk_bytes.max(1)).unwrap_or(65_536);

        loop {
            let Some(body) = guard.inbound_body.as_mut() else {
                guard.inbound_eof = true;
                guard.inbound_queue.push_back((Bytes::new(), false));
                guard.mojo_wants_receive = false;
                return true;
            };
            match body.as_mut().poll_frame(cx) {
                Poll::Pending => return false,
                Poll::Ready(None) => {
                    guard.inbound_body = None;
                    guard.inbound_eof = true;
                    guard.inbound_queue.push_back((Bytes::new(), false));
                    guard.mojo_wants_receive = false;
                    return true;
                }
                Poll::Ready(Some(Ok(frame))) => {
                    if let Ok(mut data) = frame.into_data() {
                        if data.is_empty() {
                            continue;
                        }
                        // Slice large network reads into bounded `max_body_chunk_bytes` pieces
                        // with zero copies (`Bytes::split_to` increments refcount only).
                        while data.len() > max_chunk {
                            let piece = data.split_to(max_chunk);
                            guard.inbound_queue.push_back((piece, true));
                        }
                        if !data.is_empty() {
                            guard.inbound_queue.push_back((data, true));
                        }
                        guard.mojo_wants_receive = false;
                        return true;
                    }
                    // Skip inbound trailers frame and poll next.
                }
                Poll::Ready(Some(Err(_))) => {
                    guard.inbound_body = None;
                    guard.inbound_eof = true;
                    guard.mojo_wants_receive = false;
                    drop(guard);
                    self.peer_disconnected.store(true, Ordering::Release);
                    return true;
                }
            }
        }
    }

    pub fn on_mojo_finished(&self, status: AsgiStatus) {
        let mut guard = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        guard.inbound_body = None;
        let head_tx = guard.head_tx.take();
        let body_tx = if head_tx.is_none() && !guard.body_finished && status != AsgiStatus::Ok {
            guard.body_tx.take()
        } else {
            None
        };
        drop(guard);
        if let Some(head_tx) = head_tx {
            // App finished without committing a response head — send clean 500.
            let mut resp = http::Response::new(Body::from(Bytes::from_static(
                b"Internal Server Error",
            )));
            *resp.status_mut() = StatusCode::INTERNAL_SERVER_ERROR;
            let _ = head_tx.send(resp);
        } else if let Some(tx) = body_tx {
            let _ = tx.try_send(Err(std::io::Error::new(
                std::io::ErrorKind::BrokenPipe,
                "asgi response aborted before completion",
            )));
        }
    }
}

/// Kind-tagged ASGI invocation backing every opaque `rust_invocation` C-ABI pointer.
#[allow(clippy::large_enum_variant)]
pub enum InvocationBody {
    Http(HttpInvocation),
    WebSocket(WsInvocation),
    Lifespan(LifespanInvocation),
}

/// Unified invocation handle owning immutable `ScopeMetadata` + typed protocol state.
pub struct AsgiInvocation {
    pub scope: ScopeMetadata,
    pub body: InvocationBody,
}

impl AsgiInvocation {
    #[must_use]
    pub const fn new_http(scope: ScopeMetadata, http: HttpInvocation) -> Self {
        Self {
            scope,
            body: InvocationBody::Http(http),
        }
    }

    #[must_use]
    pub const fn new_websocket(scope: ScopeMetadata, ws: WsInvocation) -> Self {
        Self {
            scope,
            body: InvocationBody::WebSocket(ws),
        }
    }

    #[must_use]
    pub const fn new_lifespan(lifespan: LifespanInvocation) -> Self {
        Self {
            scope: ScopeMetadata::lifespan(),
            body: InvocationBody::Lifespan(lifespan),
        }
    }

    #[must_use]
    pub fn is_committed(&self) -> bool {
        match &self.body {
            InvocationBody::Http(h) => h.is_committed(),
            InvocationBody::WebSocket(ws) => ws.is_committed(),
            InvocationBody::Lifespan(ls) => ls.is_committed(),
        }
    }

    pub fn try_receive(&self, out_event: &mut AsgiReceiveEvent) -> AsgiStatus {
        match &self.body {
            InvocationBody::Http(h) => h.try_receive(out_event),
            InvocationBody::WebSocket(ws) => ws.try_receive(out_event),
            InvocationBody::Lifespan(ls) => ls.try_receive(out_event),
        }
    }
}

impl AsgiInvocationDriver for AsgiInvocation {
    fn poll_transport(&self, cx: &mut Context<'_>) -> bool {
        match &self.body {
            InvocationBody::Http(h) => h.poll_transport(cx),
            InvocationBody::WebSocket(ws) => ws.poll_transport(cx),
            InvocationBody::Lifespan(ls) => ls.poll_transport(cx),
        }
    }

    fn on_mojo_finished(&self, status: AsgiStatus) {
        match &self.body {
            InvocationBody::Http(h) => h.on_mojo_finished(status),
            InvocationBody::WebSocket(ws) => ws.on_mojo_finished(status),
            InvocationBody::Lifespan(ls) => ls.on_mojo_finished(status),
        }
    }

    fn as_invocation_ptr(&self) -> *mut c_void {
        core::ptr::from_ref(self).cast_mut().cast::<c_void>()
    }
}
