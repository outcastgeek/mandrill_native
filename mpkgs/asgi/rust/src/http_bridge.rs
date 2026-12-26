//! ASGI 3.0 HTTP bridge and unified `AsgiInvocation` dispatch handle.
//!
//! Provides zero-copy scope projection, streaming pull-driven request body, bounded
//! backpressure response channel, trailers, automatic HEAD suppression, and atomic
//! single-shot response fast-path.

use crate::abi::{
    ASGI_EVENT_HTTP_DISCONNECT, ASGI_EVENT_HTTP_REQUEST, ASGI_HTTP_VERSION_10,
    ASGI_HTTP_VERSION_11, ASGI_HTTP_VERSION_20, ASGI_HTTP_VERSION_30, ASGI_QUICK_BODY_MOJO_OWNED,
    ASGI_QUICK_BODY_NONE, ASGI_QUICK_BODY_STATIC, ASGI_QUICK_MAX_HEADERS, ASGI_SCOPE_HTTP,
    AsgiExtensionEntry, AsgiForeignBytes, AsgiHeaderPair, AsgiHostCapacities, AsgiMojoOwnedBytes,
    AsgiQuickReply, AsgiReceiveEvent, AsgiScopeHeaderView, AsgiSlice, AsgiStatus,
};
use crate::bytes_bridge::{
    BridgeAllocatorCache, mojo_owned_to_bytes, mojo_static_to_bytes, take_foreign_bytes,
};
use crate::driver_future::AsgiInvocationDriver;
use crate::extension_hooks::{AsgiBridgeEnv, AsgiBridgeError, OwnedExtensionEntry};
use crate::input_bridge::{AccountedMultipartSlot, FormReadSlot};
use crate::lifespan_bridge::LifespanInvocation;
use crate::wake_bridge::WakeBridge;
use crate::ws_bridge::WsInvocation;
use effect::EffectConstruction;
use effect::memory::{PreparedMemory, RegionAllocator, RegionalOwner, RunFrames};
use effect_server::native::axum::body::Body;
use effect_server::native::bytes::Bytes;
use effect_server::native::http::{self, HeaderMap, HeaderName, HeaderValue, StatusCode, Version};
use effect_server::{
    BodyStatus, OutputLimit, PreparedNativeBytesPool, Reply, Request, ServerError,
    check_output_headers,
};
use http_body::{Body as HttpBody, Frame};
use mojo_effect_bridge::allocator::StackIpBuf;
use percent_encoding::percent_decode;
use std::borrow::Cow;
use std::collections::VecDeque;
use std::ffi::c_void;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use effect::memory::MetadataLock;
use std::sync::{Arc, OnceLock};
use std::task::{Context, Poll};
use tokio::sync::{mpsc, oneshot};

/// Discriminant at offset 0 of every `rust_invocation` C-ABI target struct so scope-inspection
/// calls work zero-alloc on both live `AsgiInvocation` and stack-local `SyncFastInvocation`.
#[repr(u8)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum InvocationTag {
    Live = 1,
    SyncFast = 2,
}

#[derive(Clone, Copy, Debug, Default)]
struct ByteRange {
    start: usize,
    len: usize,
}

impl ByteRange {
    #[inline]
    fn slice(self, buf: &[u8]) -> &[u8] {
        let end = self.start.saturating_add(self.len);
        let Some(slice) = buf.get(self.start..end) else {
            return &[];
        };
        slice
    }
}

#[inline]
fn push_range(buf: &mut Vec<u8>, bytes: &[u8]) -> ByteRange {
    let start = buf.len();
    buf.extend_from_slice(bytes);
    ByteRange {
        start,
        len: bytes.len(),
    }
}

enum HostBytes<'a> {
    Borrowed(&'a [u8]),
    Stack(StackIpBuf),
}

impl HostBytes<'_> {
    #[inline]
    fn as_bytes(&self) -> &[u8] {
        match self {
            Self::Borrowed(bytes) => bytes,
            Self::Stack(buf) => buf.as_bytes(),
        }
    }
}

/// Zero-allocation percent-decoded path: borrows directly from `raw` when `%` is absent.
#[inline]
fn decode_path_bytes(raw: &[u8]) -> Cow<'_, [u8]> {
    if !raw.contains(&b'%') {
        return Cow::Borrowed(raw);
    }
    match percent_decode(raw).decode_utf8_lossy() {
        Cow::Borrowed(s) => Cow::Borrowed(s.as_bytes()),
        Cow::Owned(s) => Cow::Owned(s.into_bytes()),
    }
}

#[inline]
const fn encode_http_version(version: Version) -> u8 {
    match version {
        Version::HTTP_10 => ASGI_HTTP_VERSION_10,
        Version::HTTP_2 => ASGI_HTTP_VERSION_20,
        Version::HTTP_3 => ASGI_HTTP_VERSION_30,
        _ => ASGI_HTTP_VERSION_11,
    }
}

fn validated_header_limits(capacities: &AsgiHostCapacities) -> Result<(usize, usize), AsgiStatus> {
    let max_fields =
        usize::try_from(capacities.max_response_header_fields).map_err(|_| AsgiStatus::Config)?;
    let max_bytes =
        usize::try_from(capacities.max_response_header_bytes).map_err(|_| AsgiStatus::Config)?;
    if max_fields == 0 || max_bytes == 0 {
        return Err(AsgiStatus::Config);
    }
    Ok((max_fields, max_bytes))
}

/// Zero-`Vec` stack-local scope projection borrowing directly from `effect_server::Request`
/// for the 1-FFI synchronous fast path.
pub struct BorrowedScope<'a> {
    kind: u8,
    http_version_code: u8,
    client_port: u16,
    server_port: u16,
    method: &'a [u8],
    scheme: &'static [u8],
    path: Cow<'a, [u8]>,
    raw_path: &'a [u8],
    root_path: &'a [u8],
    query_string: &'a [u8],
    client_host: Option<StackIpBuf>,
    server_host: HostBytes<'a>,
    header_count: usize,
    extension_count: usize,
}

impl<'a> BorrowedScope<'a> {
    #[must_use]
    pub fn from_request(
        kind: u8,
        request: &'a Request,
        server_addr: SocketAddr,
        root_path: &'a [u8],
        extensions: &'a [OwnedExtensionEntry],
    ) -> Self {
        Self::build(
            kind,
            request,
            HostBytes::Stack(StackIpBuf::format_ip(server_addr.ip())),
            server_addr.port(),
            root_path,
            extensions,
        )
    }

    #[must_use]
    pub(crate) fn from_request_preformatted(
        kind: u8,
        request: &'a Request,
        server_host: &'a [u8],
        server_port: u16,
        root_path: &'a [u8],
        extensions: &'a [OwnedExtensionEntry],
    ) -> Self {
        Self::build(
            kind,
            request,
            HostBytes::Borrowed(server_host),
            server_port,
            root_path,
            extensions,
        )
    }

    fn build(
        kind: u8,
        request: &'a Request,
        server_host: HostBytes<'a>,
        server_port: u16,
        root_path: &'a [u8],
        extensions: &'a [OwnedExtensionEntry],
    ) -> Self {
        let raw_path = request.uri().path().as_bytes();
        let path = decode_path_bytes(raw_path);
        let query_string = request.uri().query().map_or(&[][..], str::as_bytes);
        let peer = request.with_extensions(|ext| ext.get::<SocketAddr>().copied());
        let (client_host, client_port) = peer.map_or((None, 0), |addr| {
            (Some(StackIpBuf::format_ip(addr.ip())), addr.port())
        });
        let scheme: &'static [u8] = if kind == ASGI_SCOPE_HTTP {
            b"http"
        } else {
            b"ws"
        };
        let method: &'a [u8] = if kind == ASGI_SCOPE_HTTP {
            request.method().as_str().as_bytes()
        } else {
            &[]
        };
        Self {
            kind,
            http_version_code: encode_http_version(request.version()),
            client_port,
            server_port,
            method,
            scheme,
            path,
            raw_path,
            root_path,
            query_string,
            client_host,
            server_host,
            header_count: request.headers().len(),
            extension_count: extensions.len(),
        }
    }

    /// Borrow a C-ABI `AsgiScopeHeaderView` valid while `self` remains pinned on the caller's stack.
    #[must_use]
    pub fn header_view(&self) -> AsgiScopeHeaderView {
        AsgiScopeHeaderView {
            kind: self.kind,
            http_version_code: self.http_version_code,
            is_tls: 0,
            pad: 0,
            client_port: self.client_port,
            server_port: self.server_port,
            method: AsgiSlice::from_bytes(self.method),
            scheme: AsgiSlice::from_bytes(self.scheme),
            path: AsgiSlice::from_bytes(self.path.as_ref()),
            raw_path: AsgiSlice::from_bytes(self.raw_path),
            root_path: AsgiSlice::from_bytes(self.root_path),
            query_string: AsgiSlice::from_bytes(self.query_string),
            client_host: AsgiSlice::from_bytes(
                self.client_host.as_ref().map_or(&[], StackIpBuf::as_bytes),
            ),
            server_host: AsgiSlice::from_bytes(self.server_host.as_bytes()),
            header_count: self.header_count,
            extension_count: self.extension_count,
        }
    }
}

/// Stack-local `rust_invocation` handle passed into `AsgiAppVTable::fast_sync`.
///
/// Enables zero-allocation `header_at`, `extension_find`, validators, negotiation, field extraction,
/// path capture, and SSE cursor reads without heap-allocating `AsgiInvocation`.
#[repr(C)]
pub struct SyncFastInvocation<'a> {
    tag: InvocationTag,
    view: AsgiScopeHeaderView,
    request: &'a Request,
    extensions: &'a [OwnedExtensionEntry],
}

impl<'a> SyncFastInvocation<'a> {
    #[must_use]
    pub const fn new(
        view: AsgiScopeHeaderView,
        request: &'a Request,
        extensions: &'a [OwnedExtensionEntry],
    ) -> Self {
        Self {
            tag: InvocationTag::SyncFast,
            view,
            request,
            extensions,
        }
    }

    #[must_use]
    pub const fn as_ptr(&self) -> *mut c_void {
        core::ptr::from_ref(self).cast_mut().cast::<c_void>()
    }

    #[must_use]
    pub const fn header_view(&self) -> AsgiScopeHeaderView {
        self.view
    }

    #[must_use]
    pub const fn request(&self) -> &'a Request {
        self.request
    }

    #[must_use]
    pub fn header_at(&self, idx: usize) -> Option<AsgiHeaderPair> {
        self.request
            .headers()
            .iter()
            .nth(idx)
            .map(|(name, value)| AsgiHeaderPair {
                name: AsgiSlice::from_bytes(name.as_str().as_bytes()),
                value: AsgiSlice::from_bytes(value.as_bytes()),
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

/// Immutable request/connection scope metadata stored in a single flat byte arena
/// (1 buffer allocation instead of 15–30 per-field `Vec<u8>` allocations).
pub struct ScopeMetadata {
    pub kind: u8,
    pub http_version_code: u8,
    pub is_tls: u8,
    pub client_port: u16,
    pub server_port: u16,
    buf: Vec<u8>,
    method: ByteRange,
    scheme: ByteRange,
    path: ByteRange,
    raw_path: ByteRange,
    root_path: ByteRange,
    query_string: ByteRange,
    client_host: ByteRange,
    server_host: ByteRange,
    headers: Vec<(ByteRange, ByteRange)>,
    pub extensions: Vec<OwnedExtensionEntry>,
}

impl ScopeMetadata {
    /// Project an incoming HTTP or WebSocket `effect_server::Request` into flat-arena ASGI 3.0 scope metadata.
    #[must_use]
    pub fn from_request(
        kind: u8,
        request: &Request,
        server_addr: SocketAddr,
        root_path_bytes: &[u8],
        extensions: Vec<OwnedExtensionEntry>,
    ) -> Self {
        let server_ip = StackIpBuf::format_ip(server_addr.ip());
        Self::from_request_with_server_host(
            kind,
            request,
            server_ip.as_bytes(),
            server_addr.port(),
            root_path_bytes,
            extensions,
        )
    }

    #[must_use]
    pub(crate) fn from_request_with_server_host(
        kind: u8,
        request: &Request,
        server_host_bytes: &[u8],
        server_port: u16,
        root_path_bytes: &[u8],
        extensions: Vec<OwnedExtensionEntry>,
    ) -> Self {
        let http_version_code = encode_http_version(request.version());
        let raw_path_bytes = request.uri().path().as_bytes();
        let decoded_path = decode_path_bytes(raw_path_bytes);
        let path_bytes = decoded_path.as_ref();
        let query_bytes = request.uri().query().map_or(&[][..], str::as_bytes);
        let peer = request.with_extensions(|ext| ext.get::<SocketAddr>().copied());
        let (client_ip, client_port) = peer.map_or((None, 0), |addr| {
            (Some(StackIpBuf::format_ip(addr.ip())), addr.port())
        });
        let client_ip_bytes = client_ip.as_ref().map_or(&[][..], StackIpBuf::as_bytes);

        let scheme_bytes: &[u8] = if kind == ASGI_SCOPE_HTTP {
            b"http"
        } else {
            b"ws"
        };
        let method_bytes: &[u8] = if kind == ASGI_SCOPE_HTTP {
            request.method().as_str().as_bytes()
        } else {
            &[]
        };

        let mut total_bytes = method_bytes.len()
            + scheme_bytes.len()
            + path_bytes.len()
            + raw_path_bytes.len()
            + root_path_bytes.len()
            + query_bytes.len()
            + client_ip_bytes.len()
            + server_host_bytes.len();
        for (name, value) in request.headers() {
            total_bytes = total_bytes
                .saturating_add(name.as_str().len())
                .saturating_add(value.len());
        }

        let mut buf = Vec::with_capacity(total_bytes);
        let method = push_range(&mut buf, method_bytes);
        let scheme = push_range(&mut buf, scheme_bytes);
        let path = push_range(&mut buf, path_bytes);
        let raw_path = push_range(&mut buf, raw_path_bytes);
        let root_path = push_range(&mut buf, root_path_bytes);
        let query_string = push_range(&mut buf, query_bytes);
        let client_host = push_range(&mut buf, client_ip_bytes);
        let server_host = push_range(&mut buf, server_host_bytes);

        let mut headers = Vec::with_capacity(request.headers().len());
        for (name, value) in request.headers() {
            let nr = push_range(&mut buf, name.as_str().as_bytes());
            let vr = push_range(&mut buf, value.as_bytes());
            headers.push((nr, vr));
        }

        Self {
            kind,
            http_version_code,
            is_tls: 0,
            client_port,
            server_port,
            buf,
            method,
            scheme,
            path,
            raw_path,
            root_path,
            query_string,
            client_host,
            server_host,
            headers,
            extensions,
        }
    }

    /// Empty scope metadata for ASGI 3.0 `lifespan`.
    #[must_use]
    pub const fn lifespan() -> Self {
        let empty = ByteRange { start: 0, len: 0 };
        Self {
            kind: crate::abi::ASGI_SCOPE_LIFESPAN,
            http_version_code: 0,
            is_tls: 0,
            client_port: 0,
            server_port: 0,
            buf: Vec::new(),
            method: empty,
            scheme: empty,
            path: empty,
            raw_path: empty,
            root_path: empty,
            query_string: empty,
            client_host: empty,
            server_host: empty,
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
            method: AsgiSlice::from_bytes(self.method.slice(&self.buf)),
            scheme: AsgiSlice::from_bytes(self.scheme.slice(&self.buf)),
            path: AsgiSlice::from_bytes(self.path.slice(&self.buf)),
            raw_path: AsgiSlice::from_bytes(self.raw_path.slice(&self.buf)),
            root_path: AsgiSlice::from_bytes(self.root_path.slice(&self.buf)),
            query_string: AsgiSlice::from_bytes(self.query_string.slice(&self.buf)),
            client_host: AsgiSlice::from_bytes(self.client_host.slice(&self.buf)),
            server_host: AsgiSlice::from_bytes(self.server_host.slice(&self.buf)),
            header_count: self.headers.len(),
            extension_count: self.extensions.len(),
        }
    }

    #[must_use]
    pub fn header_at(&self, idx: usize) -> Option<AsgiHeaderPair> {
        self.headers.get(idx).map(|(name, value)| AsgiHeaderPair {
            name: AsgiSlice::from_bytes(name.slice(&self.buf)),
            value: AsgiSlice::from_bytes(value.slice(&self.buf)),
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

/// Lazily allocated shared flags between `HttpInvocation` and streaming `AsgiResponseBody`.
struct ResponseStreamFlags {
    peer_disconnected: AtomicBool,
    backpressured: AtomicBool,
}

/// Custom streaming response body pulling frames from a bounded channel and waking
/// `WakeBridge` only when Mojo paused for backpressure or when the client drops early.
struct AsgiResponseBody {
    rx: mpsc::Receiver<Result<Frame<Bytes>, std::io::Error>>,
    wake_bridge: Arc<WakeBridge>,
    flags: Arc<ResponseStreamFlags>,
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
                // Freed a bounded channel slot — wake Mojo producer ONLY if it paused for backpressure.
                if self.flags.backpressured.swap(false, Ordering::SeqCst) {
                    self.wake_bridge.wake();
                }
                Poll::Ready(Some(frame))
            }
            Poll::Ready(None) => {
                self.finished = true;
                if self.flags.backpressured.swap(false, Ordering::SeqCst) {
                    self.wake_bridge.wake();
                }
                Poll::Ready(None)
            }
        }
    }
}

impl Drop for AsgiResponseBody {
    fn drop(&mut self) {
        if !self.finished {
            self.flags.peer_disconnected.store(true, Ordering::Release);
        }
        self.rx.close();
        if !self.finished || self.flags.backpressured.swap(false, Ordering::SeqCst) {
            self.wake_bridge.wake();
        }
    }
}

#[inline]
fn parse_header_name(bytes: &[u8]) -> Result<HeaderName, AsgiStatus> {
    match bytes {
        b"content-type" => Ok(http::header::CONTENT_TYPE),
        b"content-length" => Ok(http::header::CONTENT_LENGTH),
        b"cache-control" => Ok(http::header::CACHE_CONTROL),
        b"connection" => Ok(http::header::CONNECTION),
        b"location" => Ok(http::header::LOCATION),
        b"etag" => Ok(http::header::ETAG),
        b"vary" => Ok(http::header::VARY),
        b"server" => Ok(http::header::SERVER),
        b"date" => Ok(http::header::DATE),
        b"set-cookie" => Ok(http::header::SET_COOKIE),
        b"trailer" => Ok(http::header::TRAILER),
        b"content-encoding" => Ok(http::header::CONTENT_ENCODING),
        b"transfer-encoding" => Ok(http::header::TRANSFER_ENCODING),
        b"access-control-allow-origin" => Ok(http::header::ACCESS_CONTROL_ALLOW_ORIGIN),
        b"x-content-type-options" => Ok(HeaderName::from_static("x-content-type-options")),
        b"x-request-id" => Ok(HeaderName::from_static("x-request-id")),
        _ => HeaderName::from_bytes(bytes).map_err(|_| AsgiStatus::Invalid),
    }
}

#[inline]
fn parse_header_value(bytes: &[u8]) -> Result<HeaderValue, AsgiStatus> {
    match bytes {
        b"text/plain" => Ok(HeaderValue::from_static("text/plain")),
        b"text/plain; charset=utf-8" => Ok(HeaderValue::from_static("text/plain; charset=utf-8")),
        b"application/json" => Ok(HeaderValue::from_static("application/json")),
        b"application/json; charset=utf-8" => {
            Ok(HeaderValue::from_static("application/json; charset=utf-8"))
        }
        b"application/octet-stream" => Ok(HeaderValue::from_static("application/octet-stream")),
        b"text/html; charset=utf-8" => Ok(HeaderValue::from_static("text/html; charset=utf-8")),
        b"text/html" => Ok(HeaderValue::from_static("text/html")),
        b"no-store" => Ok(HeaderValue::from_static("no-store")),
        b"no-cache" => Ok(HeaderValue::from_static("no-cache")),
        b"no-cache, no-store, must-revalidate" => Ok(HeaderValue::from_static(
            "no-cache, no-store, must-revalidate",
        )),
        b"nosniff" => Ok(HeaderValue::from_static("nosniff")),
        b"close" => Ok(HeaderValue::from_static("close")),
        b"keep-alive" => Ok(HeaderValue::from_static("keep-alive")),
        b"*" => Ok(HeaderValue::from_static("*")),
        b"" => Ok(HeaderValue::from_static("")),
        _ => HeaderValue::from_bytes(bytes).map_err(|_| AsgiStatus::Invalid),
    }
}

/// Parse and validate response headers against the consumer's `AsgiHostCapacities`
/// delegating final field/byte enforcement directly to `effect_server::check_output_headers`.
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
    if header_count == 0 {
        return Ok(HeaderMap::new());
    }
    if headers_ptr.is_null() {
        return Err(AsgiStatus::Invalid);
    }
    if header_count > max_fields {
        return Err(AsgiStatus::OutputLimit);
    }
    let mut map = HeaderMap::with_capacity(header_count);
    // SAFETY: caller passed `header_count` contiguous `AsgiHeaderPair` entries (`header_count > 0`).
    let pairs = unsafe { core::slice::from_raw_parts(headers_ptr, header_count) };
    for pair in pairs {
        // SAFETY: slice pointers are valid for the synchronous FFI call duration.
        let name_bytes = unsafe { pair.name.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
        let value_bytes = unsafe { pair.value.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
        let name = parse_header_name(name_bytes)?;
        let value = parse_header_value(value_bytes)?;
        map.append(name, value);
    }
    check_output_headers(&map, max_fields, max_bytes, field_err, byte_err)
        .map_err(|_| AsgiStatus::OutputLimit)?;
    Ok(map)
}

#[must_use]
fn is_bodyless_status(status: StatusCode) -> bool {
    BodyStatus::new(status).is_err()
}

/// Release any Mojo-owned body inside an unused `AsgiQuickReply` so payload slots never leak.
pub fn drop_unused_quick_reply(reply: &AsgiQuickReply) {
    if reply.body_kind == ASGI_QUICK_BODY_MOJO_OWNED {
        let _ = mojo_owned_to_bytes(reply.owned_body);
    }
}

/// Convert a Mojo-populated `AsgiQuickReply` into a validated `http::Response<Body>`
/// in a single step with zero intermediate bridge allocations.
///
/// # Errors
/// Returns `AsgiStatus::Protocol`, `AsgiStatus::Invalid`, or `AsgiStatus::OutputLimit`
/// after releasing any Mojo-owned payload bytes cleanly.
///
/// # Safety
/// Static body/header slices inside `reply` must reference valid `'static` or synchronous memory
/// per `AsgiQuickReply`'s C-ABI contract.
pub unsafe fn build_quick_reply_response(
    reply: &AsgiQuickReply,
    is_head_request: bool,
    capacities: &AsgiHostCapacities,
) -> Result<http::Response<Body>, AsgiStatus> {
    // Take ownership of any Mojo-owned payload FIRST so early error returns drop it cleanly.
    let bytes = match reply.body_kind {
        ASGI_QUICK_BODY_NONE => Bytes::new(),
        ASGI_QUICK_BODY_STATIC => unsafe { mojo_static_to_bytes(reply.static_body)? },
        ASGI_QUICK_BODY_MOJO_OWNED => mojo_owned_to_bytes(reply.owned_body)?,
        _ => return Err(AsgiStatus::Invalid),
    };
    let status = StatusCode::from_u16(reply.status).map_err(|_| AsgiStatus::Protocol)?;
    let bodyless = is_bodyless_status(status);
    if bodyless && !bytes.is_empty() {
        return Err(AsgiStatus::Protocol);
    }
    let header_count = usize::from(reply.header_count);
    if header_count > ASGI_QUICK_MAX_HEADERS {
        return Err(AsgiStatus::OutputLimit);
    }
    let (max_fields, max_bytes) = validated_header_limits(capacities)?;
    let headers = unsafe {
        parse_and_validate_headers(
            reply.headers.as_ptr(),
            header_count,
            max_fields,
            max_bytes,
            OutputLimit::HeadFields,
            OutputLimit::HeadBytes,
        )?
    };
    let body = if is_head_request || bodyless || bytes.is_empty() {
        Body::empty()
    } else {
        Body::from(bytes)
    };
    let mut response = http::Response::new(body);
    *response.status_mut() = status;
    *response.headers_mut() = headers;
    Ok(response)
}

enum ReserveOutcome<'a> {
    Permit(mpsc::Permit<'a, Result<Frame<Bytes>, std::io::Error>>),
    Pending,
    Closed,
}

enum SendStep {
    Sent,
    Pending,
    Closed,
    Failed(AsgiStatus),
}

/// Response handed from `HttpInvocation` back to `run_asgi_endpoint`.
pub enum CommittedResponse {
    /// Already-constructed native HTTP response (atomic single-shot or streaming channel).
    Native(http::Response<Body>),
    /// Full `effect_server::Reply` (e.g. `Reply::file_path` with RFC 9110 Range / `If-Range` /
    /// validators / HEAD suppression executed directly by `effect_server`).
    Reply(Box<Reply<AsgiBridgeError, AsgiBridgeEnv>>),
}

/// Synchronously claim the single-owner native `Body` from `request` on first raw consumer.
fn claim_request_body(request: &Request) -> Result<Body, ServerError> {
    use core::future::Future;
    let waker = core::task::Waker::noop();
    let mut cx = Context::from_waker(waker);
    let mut fut = core::pin::pin!(request.with_native_body(|body| core::future::ready(Ok(body))));
    match fut.as_mut().poll(&mut cx) {
        Poll::Ready(result) => result,
        Poll::Pending => Err(ServerError::BodyClaimed),
    }
}

#[allow(clippy::struct_excessive_bools)]
struct HttpState {
    inbound_body: Option<Body>,
    inbound_claimed: bool,
    inbound_queue: VecDeque<(Bytes, bool)>,
    inbound_eof: bool,
    inbound_eof_delivered: bool,
    mojo_wants_receive: bool,
    disconnect_delivered: bool,
    head_tx: Option<oneshot::Sender<CommittedResponse>>,
    body_tx: Option<mpsc::Sender<Result<Frame<Bytes>, std::io::Error>>>,
    body_finished: bool,
    trailers_declared: bool,
    trailers_finished: bool,
    response_status_bodyless: bool,
}

/// Live ASGI 3.0 HTTP invocation state shared between `MojoEffectFuture` and C-ABI calls.
///
/// Retains the real cloned `effect_server::Request` and claims its inbound `Body` lazily on
/// first raw `try_receive`, preserving strict single-consumer `BodyClaimed` mutual exclusion
/// while allowing `Request::read_byte_form`, `Request::with_multipart`, `ResourceValidators`,
/// `sse_cursor`, and `path_capture` to operate directly on the real `Request`.
pub struct HttpInvocation {
    request: Request,
    env: Arc<AsgiBridgeEnv>,
    frames: RunFrames,
    construction: EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
    memory: RegionalOwner<PreparedMemory<'static>, RegionAllocator<'static>>,
    native_bytes_pool: Option<PreparedNativeBytesPool>,
    bridge_allocator: BridgeAllocatorCache,
    capacities: AsgiHostCapacities,
    is_head_request: bool,
    wake_bridge: Arc<WakeBridge>,
    committed: AtomicBool,
    peer_disconnected: AtomicBool,
    stream_flags: OnceLock<Arc<ResponseStreamFlags>>,
    state: MetadataLock<HttpState>,
    form_read: MetadataLock<Option<FormReadSlot>>,
    accounted_multipart: MetadataLock<Option<AccountedMultipartSlot>>,
}

impl HttpInvocation {
    /// Construct a lazy-body `HttpInvocation` retaining the cloned `effect_server::Request`
    /// and request execution handles.
    #[must_use]
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        request: Request,
        env: Arc<AsgiBridgeEnv>,
        frames: RunFrames,
        construction: EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
        memory: RegionalOwner<PreparedMemory<'static>, RegionAllocator<'static>>,
        native_bytes_pool: Option<PreparedNativeBytesPool>,
        capacities: AsgiHostCapacities,
        head_tx: oneshot::Sender<CommittedResponse>,
        wake_bridge: Arc<WakeBridge>,
    ) -> Self {
        let is_head_request = *request.method() == http::Method::HEAD;
        Self {
            request,
            env,
            frames,
            construction,
            memory,
            native_bytes_pool,
            bridge_allocator: BridgeAllocatorCache::new(),
            capacities,
            is_head_request,
            wake_bridge,
            committed: AtomicBool::new(false),
            peer_disconnected: AtomicBool::new(false),
            stream_flags: OnceLock::new(),
            state: MetadataLock::new(HttpState {
                inbound_body: None,
                inbound_claimed: false,
                inbound_queue: VecDeque::new(),
                inbound_eof: false,
                inbound_eof_delivered: false,
                mojo_wants_receive: false,
                disconnect_delivered: false,
                head_tx: Some(head_tx),
                body_tx: None,
                body_finished: false,
                trailers_declared: false,
                trailers_finished: false,
                response_status_bodyless: false,
            }),
            form_read: MetadataLock::new(None),
            accounted_multipart: MetadataLock::new(None),
        }
    }

    /// Borrow the retained real `effect_server::Request`.
    #[must_use]
    pub const fn request(&self) -> &Request {
        &self.request
    }

    /// Borrow the request-scoped `AsgiBridgeEnv`.
    #[must_use]
    pub const fn env(&self) -> &Arc<AsgiBridgeEnv> {
        &self.env
    }

    /// Borrow the host's prepared regional `RunFrames`.
    #[must_use]
    pub const fn frames(&self) -> &RunFrames {
        &self.frames
    }

    /// Borrow the host's regional `EffectConstruction`.
    #[must_use]
    pub const fn construction(&self) -> &EffectConstruction<AsgiBridgeEnv, AsgiBridgeError> {
        &self.construction
    }

    /// Borrow the consumer's regional `PreparedMemory<'static>`.
    #[must_use]
    pub fn memory(&self) -> &PreparedMemory<'static> {
        &self.memory
    }

    /// Borrow the optional `PreparedNativeBytesPool` in `REGION_BODIES`.
    #[must_use]
    pub const fn native_bytes_pool(&self) -> Option<&PreparedNativeBytesPool> {
        self.native_bytes_pool.as_ref()
    }

    /// Borrow the cached `REGION_BRIDGE` allocator for zero-copy foreign leases.
    #[must_use]
    pub const fn bridge_allocator(&self) -> &BridgeAllocatorCache {
        &self.bridge_allocator
    }

    /// Borrow the host's validated capacities.
    #[must_use]
    pub const fn capacities(&self) -> &AsgiHostCapacities {
        &self.capacities
    }

    /// Borrow the cross-runtime `WakeBridge`.
    #[must_use]
    pub const fn wake_bridge(&self) -> &Arc<WakeBridge> {
        &self.wake_bridge
    }

    /// Borrow the non-blocking form-read slot scoped to this invocation.
    #[must_use]
    pub(crate) const fn form_read_slot(&self) -> &MetadataLock<Option<FormReadSlot>> {
        &self.form_read
    }

    /// Borrow the non-blocking accounted-multipart slot scoped to this invocation.
    #[must_use]
    pub(crate) const fn accounted_multipart_slot(
        &self,
    ) -> &MetadataLock<Option<AccountedMultipartSlot>> {
        &self.accounted_multipart
    }

    /// Send an encoded body chunk produced lazily ONLY after a bounded channel permit is reserved.
    pub(crate) fn send_encoded_body_chunk<F>(&self, more_body: bool, make_bytes: F) -> AsgiStatus
    where
        F: FnOnce() -> Result<Bytes, AsgiStatus>,
    {
        self.send_body_impl(more_body, make_bytes)
    }

    /// Commit an untouched `effect_server::Reply` (such as `Reply::file_path`) directly to
    /// `effect_server` once per HTTP invocation.
    pub(crate) fn commit_reply(&self, reply: Reply<AsgiBridgeError, AsgiBridgeEnv>) -> AsgiStatus {
        let head_tx = self.state.with(|guard| {
            if self.committed.load(Ordering::Acquire) {
                return None;
            }
            let head_tx = guard.head_tx.take()?;
            self.committed.store(true, Ordering::Release);
            guard.body_finished = true;
            guard.trailers_finished = true;
            Some(head_tx)
        });
        let Some(head_tx) = head_tx else {
            return AsgiStatus::Protocol;
        };
        let _ = head_tx.send(CommittedResponse::Reply(Box::new(reply)));
        AsgiStatus::Ok
    }

    #[inline]
    fn is_peer_disconnected(&self) -> bool {
        self.peer_disconnected.load(Ordering::Acquire)
            || self
                .stream_flags
                .get()
                .is_some_and(|flags| flags.peer_disconnected.load(Ordering::Acquire))
    }

    #[inline]
    fn set_peer_disconnected(&self) {
        self.peer_disconnected.store(true, Ordering::Release);
        if let Some(flags) = self.stream_flags.get() {
            flags.peer_disconnected.store(true, Ordering::Release);
        }
    }

    fn try_reserve_permit<'a>(
        &self,
        tx: &'a mpsc::Sender<Result<Frame<Bytes>, std::io::Error>>,
    ) -> ReserveOutcome<'a> {
        match tx.try_reserve() {
            Ok(permit) => ReserveOutcome::Permit(permit),
            Err(mpsc::error::TrySendError::Full(())) => {
                let Some(flags) = self.stream_flags.get() else {
                    return ReserveOutcome::Pending;
                };
                // Arm `backpressured` BEFORE re-checking `try_reserve()` so a concurrent
                // `AsgiResponseBody::poll_frame` freeing the last slot cannot be missed.
                flags.backpressured.store(true, Ordering::SeqCst);
                match tx.try_reserve() {
                    Ok(permit) => {
                        flags.backpressured.store(false, Ordering::Release);
                        ReserveOutcome::Permit(permit)
                    }
                    Err(mpsc::error::TrySendError::Full(())) => ReserveOutcome::Pending,
                    Err(mpsc::error::TrySendError::Closed(())) => {
                        flags.backpressured.store(false, Ordering::Release);
                        ReserveOutcome::Closed
                    }
                }
            }
            Err(mpsc::error::TrySendError::Closed(())) => ReserveOutcome::Closed,
        }
    }

    #[must_use]
    pub fn is_committed(&self) -> bool {
        self.committed.load(Ordering::Acquire)
    }

    pub fn mark_disconnected(&self) {
        self.set_peer_disconnected();
        self.wake_bridge.wake();
    }

    /// Non-blocking pull of the next ASGI HTTP event (`http.request` or `http.disconnect`).
    pub fn try_receive(&self, out_event: &mut AsgiReceiveEvent) -> AsgiStatus {
        enum HttpReceiveStep {
            Chunk(Bytes, bool),
            Disconnect,
            Status(AsgiStatus),
        }
        let step = self.state.with(|guard| {
            if let Some((chunk, more_body)) = guard.inbound_queue.pop_front() {
                if !more_body {
                    guard.inbound_eof_delivered = true;
                }
                return HttpReceiveStep::Chunk(chunk, more_body);
            }
            if self.is_peer_disconnected() {
                if !guard.disconnect_delivered {
                    guard.disconnect_delivered = true;
                    return HttpReceiveStep::Disconnect;
                }
                return HttpReceiveStep::Status(AsgiStatus::Disconnected);
            }
            if !guard.inbound_claimed {
                match claim_request_body(&self.request) {
                    Ok(body) => {
                        guard.inbound_body = Some(body);
                        guard.inbound_claimed = true;
                    }
                    Err(err) => {
                        return HttpReceiveStep::Status(if matches!(err, ServerError::BodyClaimed) {
                            AsgiStatus::Protocol
                        } else {
                            AsgiStatus::Defect
                        });
                    }
                }
            }
            guard.mojo_wants_receive = true;
            HttpReceiveStep::Status(AsgiStatus::Pending)
        });
        match step {
            HttpReceiveStep::Chunk(chunk, more_body) => {
                let foreign = match self.bridge_allocator.lease(&self.memory, chunk) {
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
                AsgiStatus::Ok
            }
            HttpReceiveStep::Disconnect => {
                *out_event = AsgiReceiveEvent {
                    kind: ASGI_EVENT_HTTP_DISCONNECT,
                    more_body: 0,
                    close_code: 0,
                    pad: 0,
                    payload: AsgiForeignBytes::empty(),
                };
                AsgiStatus::Ok
            }
            HttpReceiveStep::Status(status) => status,
        }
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
        let (max_fields, max_bytes) = match validated_header_limits(&self.capacities) {
            Ok(limits) => limits,
            Err(status) => return status,
        };
        let Ok(frames_cap) = usize::try_from(self.capacities.body_frames_per_request) else {
            return AsgiStatus::Config;
        };
        if frames_cap == 0 {
            return AsgiStatus::Config;
        }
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

        let committed = self.state.with(|guard| {
            if self.committed.load(Ordering::Acquire) {
                return None;
            }
            let head_tx = guard.head_tx.take()?;

            let response_body = if self.is_head_request || bodyless {
                guard.body_tx = None;
                Body::empty()
            } else {
                let (tx, rx) = mpsc::channel(frames_cap);
                let flags = Arc::clone(self.stream_flags.get_or_init(|| {
                    Arc::new(ResponseStreamFlags {
                        peer_disconnected: AtomicBool::new(
                            self.peer_disconnected.load(Ordering::Acquire),
                        ),
                        backpressured: AtomicBool::new(false),
                    })
                }));
                guard.body_tx = Some(tx);
                Body::new(AsgiResponseBody {
                    rx,
                    wake_bridge: Arc::clone(&self.wake_bridge),
                    flags,
                    finished: false,
                })
            };

            let mut response = http::Response::new(response_body);
            *response.status_mut() = status;
            *response.headers_mut() = headers;

            self.committed.store(true, Ordering::Release);
            guard.trailers_declared = has_trailers;
            guard.response_status_bodyless = bodyless;
            if bodyless {
                guard.body_finished = true;
                guard.trailers_finished = true;
            }
            Some((head_tx, response))
        });
        let Some((head_tx, response)) = committed else {
            return AsgiStatus::Protocol;
        };

        let _ = head_tx.send(CommittedResponse::Native(response));
        AsgiStatus::Ok
    }

    /// Reserve a bounded channel permit before taking ownership of Mojo's body bytes, guaranteeing
    /// zero-copy backpressure without leaking or double-releasing on `ASGI_PENDING`.
    fn send_body_impl<F>(&self, more_body: bool, make_bytes: F) -> AsgiStatus
    where
        F: FnOnce() -> Result<Bytes, AsgiStatus>,
    {
        self.state.with(|guard| {
            if !self.committed.load(Ordering::Acquire) || guard.body_finished {
                return AsgiStatus::Protocol;
            }
            if self.is_peer_disconnected() {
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

            // Check bounded channel permit BEFORE consuming caller's bytes, borrowing `body_tx`
            // without per-chunk `Sender::clone()`.
            let send_step = {
                let Some(tx) = guard.body_tx.as_ref() else {
                    return AsgiStatus::Disconnected;
                };
                match self.try_reserve_permit(tx) {
                    ReserveOutcome::Permit(permit) => match make_bytes() {
                        Ok(bytes) => {
                            if bytes.is_empty() {
                                drop(permit);
                            } else {
                                permit.send(Ok(Frame::data(bytes)));
                            }
                            SendStep::Sent
                        }
                        Err(status) => {
                            drop(permit);
                            SendStep::Failed(status)
                        }
                    },
                    ReserveOutcome::Pending => SendStep::Pending,
                    ReserveOutcome::Closed => SendStep::Closed,
                }
            };
            match send_step {
                SendStep::Sent => {}
                SendStep::Pending => return AsgiStatus::Pending,
                SendStep::Closed => {
                    self.set_peer_disconnected();
                    guard.body_tx = None;
                    return AsgiStatus::Disconnected;
                }
                SendStep::Failed(status) => return status,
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
        })
    }

    pub fn send_http_body_owned(&self, raw: AsgiMojoOwnedBytes, more_body: bool) -> AsgiStatus {
        self.send_body_impl(more_body, || mojo_owned_to_bytes(raw))
    }

    /// # Safety
    /// Caller guarantees `static_bytes` points to `'static` immutable memory.
    pub unsafe fn send_http_body_static(
        &self,
        static_bytes: AsgiSlice,
        more_body: bool,
    ) -> AsgiStatus {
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
        let (max_fields, max_bytes) = match validated_header_limits(&self.capacities) {
            Ok(limits) => limits,
            Err(status) => return status,
        };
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

        self.state.with(|guard| {
            if !self.committed.load(Ordering::Acquire)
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
            let send_step = {
                let Some(tx) = guard.body_tx.as_ref() else {
                    return AsgiStatus::Disconnected;
                };
                match self.try_reserve_permit(tx) {
                    ReserveOutcome::Permit(permit) => {
                        if trailers.is_empty() {
                            drop(permit);
                        } else {
                            permit.send(Ok(Frame::trailers(trailers)));
                        }
                        SendStep::Sent
                    }
                    ReserveOutcome::Pending => SendStep::Pending,
                    ReserveOutcome::Closed => SendStep::Closed,
                }
            };
            match send_step {
                SendStep::Sent => {}
                SendStep::Pending => return AsgiStatus::Pending,
                SendStep::Closed => {
                    self.set_peer_disconnected();
                    guard.body_tx = None;
                    return AsgiStatus::Disconnected;
                }
                SendStep::Failed(status) => return status,
            }
            if !more_trailers {
                guard.trailers_finished = true;
                guard.body_tx = None;
            }
            AsgiStatus::Ok
        })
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
        let (max_fields, max_bytes) = match validated_header_limits(&self.capacities) {
            Ok(limits) => limits,
            Err(status) => return status,
        };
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

        let committed = self.state.with(|guard| {
            if self.committed.load(Ordering::Acquire) {
                return None;
            }
            let head_tx = guard.head_tx.take()?;

            let body = if self.is_head_request || bodyless || bytes.is_empty() {
                Body::empty()
            } else {
                Body::from(bytes)
            };
            let mut response = http::Response::new(body);
            *response.status_mut() = status;
            *response.headers_mut() = headers;

            self.committed.store(true, Ordering::Release);
            guard.body_finished = true;
            guard.trailers_finished = true;
            guard.response_status_bodyless = bodyless;
            Some((head_tx, response))
        });
        let Some((head_tx, response)) = committed else {
            return AsgiStatus::Protocol;
        };

        let _ = head_tx.send(CommittedResponse::Native(response));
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

    /// Commit a stack-allocated `AsgiQuickReply` produced synchronously by `vtable.start`.
    ///
    /// # Safety
    /// `reply` must uphold the `AsgiQuickReply` C-ABI lifetime contract.
    pub unsafe fn commit_quick_reply(&self, reply: &AsgiQuickReply) -> AsgiStatus {
        let response = match unsafe {
            build_quick_reply_response(reply, self.is_head_request, &self.capacities)
        } {
            Ok(resp) => resp,
            Err(status) => return status,
        };
        let bodyless = is_bodyless_status(response.status());
        let head_tx = self.state.with(|guard| {
            if self.committed.load(Ordering::Acquire) {
                return None;
            }
            let head_tx = guard.head_tx.take()?;
            self.committed.store(true, Ordering::Release);
            guard.body_finished = true;
            guard.trailers_finished = true;
            guard.response_status_bodyless = bodyless;
            Some(head_tx)
        });
        let Some(head_tx) = head_tx else {
            return AsgiStatus::Protocol;
        };
        let _ = head_tx.send(CommittedResponse::Native(response));
        AsgiStatus::Ok
    }

    pub fn poll_transport(&self, cx: &mut Context<'_>) -> bool {
        let (wake, set_disconnected) = self.state.with(|guard| {
            if self.is_peer_disconnected() {
                let wake = guard.mojo_wants_receive && !guard.disconnect_delivered;
                if wake {
                    guard.mojo_wants_receive = false;
                }
                return (wake, false);
            }

            if !guard.mojo_wants_receive || !guard.inbound_queue.is_empty() || guard.inbound_eof {
                return (false, false);
            }

            let Ok(max_chunk) = usize::try_from(self.capacities.max_body_chunk_bytes) else {
                return (false, false);
            };
            if max_chunk == 0 {
                return (false, false);
            }

            loop {
                let Some(body) = guard.inbound_body.as_mut() else {
                    guard.inbound_eof = true;
                    guard.inbound_queue.push_back((Bytes::new(), false));
                    guard.mojo_wants_receive = false;
                    return (true, false);
                };
                match Pin::new(body).poll_frame(cx) {
                    Poll::Pending => return (false, false),
                    Poll::Ready(None) => {
                        guard.inbound_body = None;
                        guard.inbound_eof = true;
                        guard.inbound_queue.push_back((Bytes::new(), false));
                        guard.mojo_wants_receive = false;
                        return (true, false);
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
                            return (true, false);
                        }
                        // Skip inbound trailers frame and poll next.
                    }
                    Poll::Ready(Some(Err(_))) => {
                        guard.inbound_body = None;
                        guard.inbound_eof = true;
                        guard.mojo_wants_receive = false;
                        return (true, true);
                    }
                }
            }
        });
        if set_disconnected {
            self.set_peer_disconnected();
        }
        wake
    }

    pub fn on_mojo_finished(&self, status: AsgiStatus) {
        let (head_tx, body_tx) = self.state.with(|guard| {
            guard.inbound_body = None;
            let head_tx = guard.head_tx.take();
            let body_tx = if head_tx.is_none() && !guard.body_finished && status != AsgiStatus::Ok {
                guard.body_tx.take()
            } else {
                None
            };
            (head_tx, body_tx)
        });
        if let Some(slot) = self.form_read.with(Option::take) {
            slot.abort();
        }
        if let Some(slot) = self.accounted_multipart.with(Option::take) {
            slot.abort();
        }
        if let Some(head_tx) = head_tx {
            // App finished without committing a response head — send clean 500.
            let mut resp =
                http::Response::new(Body::from(Bytes::from_static(b"Internal Server Error")));
            *resp.status_mut() = StatusCode::INTERNAL_SERVER_ERROR;
            let _ = head_tx.send(CommittedResponse::Native(resp));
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
#[repr(C)]
pub struct AsgiInvocation {
    tag: InvocationTag,
    pub scope: ScopeMetadata,
    pub body: InvocationBody,
}

impl AsgiInvocation {
    #[must_use]
    pub const fn new_http(scope: ScopeMetadata, http: HttpInvocation) -> Self {
        Self {
            tag: InvocationTag::Live,
            scope,
            body: InvocationBody::Http(http),
        }
    }

    /// Trigger graceful `1001 Going Away` shutdown on a WebSocket invocation when the host stops.
    pub fn request_ws_shutdown(&self) {
        if let InvocationBody::WebSocket(ws) = &self.body {
            ws.request_server_shutdown();
        }
    }

    #[must_use]
    pub const fn new_websocket(scope: ScopeMetadata, ws: WsInvocation) -> Self {
        Self {
            tag: InvocationTag::Live,
            scope,
            body: InvocationBody::WebSocket(ws),
        }
    }

    #[must_use]
    pub const fn new_lifespan(lifespan: LifespanInvocation) -> Self {
        Self {
            tag: InvocationTag::Live,
            scope: ScopeMetadata::lifespan(),
            body: InvocationBody::Lifespan(lifespan),
        }
    }

    /// Read the offset-0 discriminant tag from an opaque `rust_invocation` C-ABI pointer.
    ///
    /// # Safety
    /// `ptr` must be a valid non-null pointer to either `AsgiInvocation` or `SyncFastInvocation`.
    #[must_use]
    pub const unsafe fn read_tag(ptr: *mut c_void) -> InvocationTag {
        unsafe { *ptr.cast::<InvocationTag>() }
    }

    /// Borrow the underlying `HttpInvocation` when this is an HTTP invocation.
    #[must_use]
    pub const fn http(&self) -> Option<&HttpInvocation> {
        match &self.body {
            InvocationBody::Http(h) => Some(h),
            InvocationBody::WebSocket(_) | InvocationBody::Lifespan(_) => None,
        }
    }

    /// Borrow the retained real `effect_server::Request` when this is an HTTP invocation.
    #[must_use]
    pub const fn request(&self) -> Option<&Request> {
        match &self.body {
            InvocationBody::Http(h) => Some(h.request()),
            InvocationBody::WebSocket(_) | InvocationBody::Lifespan(_) => None,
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

    fn scope_header_view(&self) -> AsgiScopeHeaderView {
        self.scope.header_view()
    }

    fn commit_quick_reply(&self, reply: &AsgiQuickReply) -> AsgiStatus {
        match &self.body {
            InvocationBody::Http(h) => unsafe { h.commit_quick_reply(reply) },
            InvocationBody::WebSocket(_) | InvocationBody::Lifespan(_) => {
                drop_unused_quick_reply(reply);
                AsgiStatus::Protocol
            }
        }
    }
}
