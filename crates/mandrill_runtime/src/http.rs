//! Layer-1 `HTTP/1.1` + `WebSocket` transport, reversible route registry, ordered `Pipeline`
//! stages, regional request storage (`REGION_SERVER`), streaming chunked/SSE delivery,
//! and zero-port synthetic request injection.
//!
//! Strictly upholds the Zero-Foreign-Thread-Callback invariant: Tokio accept and connection
//! tasks NEVER invoke SBCL/Coalton callbacks. Inbound requests, `WebSocket` upgrades, and
//! client disconnects are pushed solely as [`MandrillEvent`] records onto [`EventRing`].

use crate::abi::{
    MandrillEvent, MandrillEventKind, MandrillHeaderPair, MandrillHttpRequestHead,
    MandrillHttpResponseHead, MandrillPipelinePhase, MandrillPipelineStageSpec, MandrillRouteSpec,
    MandrillStatus,
};
use crate::event_ring::EventRing;
use crate::memory::REGION_SERVER;
use crate::runtime::{EventPayloadStore, MandrillRuntimeEnv};
use crate::web::{WebSubsystemState, compute_strong_etag, if_none_match_matches};
use bytes::{Buf, BytesMut};
use core::fmt::Write as _;
use core::future::Future;
use core::ops::Range;
use core::pin::pin;
use core::task::{Context, Poll, Waker};
use effect::memory::{Buffer, Bytes, Memory, MemoryError};
use effect::{Exit, QueueError};
use effect_server::Route;
use effect_server_web::csp::ResponseNonce;
use effect_tokio::RuntimeOwner;
use futures_util::future::{Either, select};
use http::{HeaderName, HeaderValue, Method, StatusCode};
use native_interop::BorrowedSlice;
use percent_encoding::{AsciiSet, CONTROLS, percent_decode_str, utf8_percent_encode};
use std::collections::{BTreeMap, BTreeSet};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, oneshot, watch};
use tokio::task::JoinHandle;

/// Route flag bit 0: allow trailing traversal segments (`*traverse`).
pub const ROUTE_FLAG_TRAVERSE: u32 = 1 << 0;
/// Route flag bit 1: route handles `WebSocket` upgrades.
pub const ROUTE_FLAG_WEBSOCKET: u32 = 1 << 1;
/// Mask of all recognized [`MandrillRouteSpec::flags`] bits.
const ROUTE_KNOWN_FLAGS: u32 = ROUTE_FLAG_TRAVERSE | ROUTE_FLAG_WEBSOCKET;

/// Response head flag bit 0: streamed chunked response body.
pub const RESPONSE_FLAG_STREAM: u16 = 1 << 0;
/// Response head flag bit 1: `Server-Sent Events` (`text/event-stream`) stream.
pub const RESPONSE_FLAG_SSE: u16 = 1 << 1;

/// RFC 6455 §1.3 `WebSocket` handshake magic GUID.
const WEBSOCKET_ACCEPT_GUID: &[u8] = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
/// RFC 6455 §5.2 `FIN` bit in first frame header byte.
const WS_FIN_BIT: u8 = 0x80;
/// RFC 6455 §5.2 reserved extension bits (`RSV1..RSV3`) mask in first frame header byte.
const WS_RSV_MASK: u8 = 0x70;
/// RFC 6455 §5.2 opcode mask in first frame header byte.
const WS_OPCODE_MASK: u8 = 0x0F;
/// RFC 6455 §5.2 `MASK` bit in second frame header byte.
const WS_MASK_BIT: u8 = 0x80;
/// RFC 6455 §5.2 7-bit payload length mask in second frame header byte.
const WS_LEN_MASK: u8 = 0x7F;
/// RFC 6455 §5.2 continuation frame opcode.
const WS_OPCODE_CONTINUATION: u8 = 0x0;
/// RFC 6455 §5.2 UTF-8 text frame opcode.
const WS_OPCODE_TEXT: u8 = 0x1;
/// RFC 6455 §5.2 binary frame opcode.
const WS_OPCODE_BINARY: u8 = 0x2;
/// RFC 6455 §5.2 connection close control frame opcode.
const WS_OPCODE_CLOSE: u8 = 0x8;
/// RFC 6455 §5.2 ping control frame opcode.
const WS_OPCODE_PING: u8 = 0x9;
/// RFC 6455 §5.2 pong control frame opcode.
const WS_OPCODE_PONG: u8 = 0xA;
/// RFC 6455 §5.2 7-bit length sentinel indicating 16-bit extended payload length.
const WS_LEN_EXT16: u8 = 126;
/// RFC 6455 §5.2 7-bit length sentinel indicating 64-bit extended payload length.
const WS_LEN_EXT64: u8 = 127;
/// RFC 6455 §5.5 maximum control frame payload length in bytes.
const WS_MAX_CONTROL_PAYLOAD: usize = 125;
/// RFC 6455 §5.2 masking key byte length.
const WS_MASK_KEY_BYTES: usize = 4;
/// RFC 6455 §5.5.1 big-endian close status code byte length.
const WS_CLOSE_CODE_BYTES: usize = 2;
/// RFC 6455 §5.2 maximum wire header length (`2` base + `8` extended64 + `4` masking key).
const WS_MAX_HEADER_BYTES: usize = 14;
/// RFC 6455 §7.4.1 Protocol Error close status code.
const WS_CLOSE_PROTOCOL_ERROR: u16 = 1002;
/// RFC 6455 §7.4.1 Invalid frame payload data (non-UTF-8) close status code.
const WS_CLOSE_INVALID_PAYLOAD: u16 = 1007;
/// RFC 6455 §7.4.1 Message Too Big close status code.
const WS_CLOSE_MESSAGE_TOO_BIG: u16 = 1009;

/// RFC 3986 path-segment escaping set matching `crates/effect_server/src/route.rs`'s `SEGMENT`.
const SEGMENT: &AsciiSet = &CONTROLS
    .add(b' ')
    .add(b'"')
    .add(b'#')
    .add(b'%')
    .add(b'/')
    .add(b':')
    .add(b';')
    .add(b'<')
    .add(b'=')
    .add(b'>')
    .add(b'?')
    .add(b'[')
    .add(b'\\')
    .add(b']')
    .add(b'^')
    .add(b'`')
    .add(b'{')
    .add(b'|')
    .add(b'}');

/// RFC 3986 query-component escaping set (escapes `&`, `=`, `+`, `#`, `%`, spaces, controls).
const QUERY_PART: &AsciiSet = &CONTROLS
    .add(b' ')
    .add(b'"')
    .add(b'#')
    .add(b'%')
    .add(b'&')
    .add(b'+')
    .add(b'<')
    .add(b'=')
    .add(b'>')
    .add(b'[')
    .add(b'\\')
    .add(b']')
    .add(b'^')
    .add(b'`')
    .add(b'{')
    .add(b'|')
    .add(b'}');

/// RFC 3986 fragment escaping set.
const FRAGMENT: &AsciiSet = &CONTROLS
    .add(b' ')
    .add(b'"')
    .add(b'%')
    .add(b'<')
    .add(b'>')
    .add(b'`');

/// Map a regional [`MemoryError`] into a stable [`MandrillStatus`].
#[must_use]
const fn map_memory_error(err: MemoryError) -> MandrillStatus {
    match err {
        MemoryError::BudgetExceeded { .. }
        | MemoryError::Exhausted { .. }
        | MemoryError::ValueTooLarge { .. }
        | MemoryError::CapacityExceeded { .. } => MandrillStatus::MemoryUnderbudget,
        MemoryError::NoSlot | MemoryError::OwnerLimit => MandrillStatus::NoSlot,
        MemoryError::Closed => MandrillStatus::Closed,
        MemoryError::UnknownRegion(_) => MandrillStatus::SubsystemDisabled,
        MemoryError::ArithmeticOverflow
        | MemoryError::CollectionReservationFailed
        | MemoryError::Busy
        | MemoryError::InvalidUtf8Boundary
        | MemoryError::InvalidRange
        | MemoryError::MissingRuntimeStorage
        | MemoryError::UnsupportedRunContract
        | MemoryError::ConstructionAlreadyBound
        | MemoryError::ConstructionUnbound
        | MemoryError::ConstructionDuplicateKey(_)
        | MemoryError::ConstructionMissingKey(_)
        | MemoryError::ConstructionTypeMismatch(_)
        | MemoryError::ConstructionAlreadyClaimed(_)
        | MemoryError::ControlPoolAlias
        | MemoryError::InvalidLayout
        | MemoryError::DuplicateRegion(_)
        | MemoryError::BackingAllocationFailed
        | MemoryError::BackingExceedsBudget { .. }
        | MemoryError::UnsupportedAlignment { .. }
        | MemoryError::Sealed
        | MemoryError::NotSealed
        | MemoryError::PreparedOnly => MandrillStatus::InternalDefect,
    }
}

/// Optional authority components for absolute reverse URL generation.
#[derive(Clone, Copy, Debug, Default)]
pub struct ReverseUrlAuthority<'a> {
    /// URI scheme (`"http"` or `"https"`).
    pub(crate) scheme: Option<&'a str>,
    /// Authority host name or IP literal.
    pub(crate) host: Option<&'a str>,
    /// Optional explicit port number.
    pub(crate) port: Option<u16>,
}

/// Completed in-process synthetic HTTP response retrieved by [`HttpServerState::with_synthetic_response`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SyntheticResponse {
    /// HTTP status code (`200`, `304`, `413`, etc.).
    pub(crate) status_code: u16,
    /// Ordered response header `(name, value)` pairs after Layer-1 `After` stages.
    pub(crate) headers: Vec<(String, String)>,
    /// Response body bytes (compressed if Layer-1 `zstd` compression applied).
    pub(crate) body: Vec<u8>,
}

/// Compiled segment inside a reversible route pattern.
#[derive(Clone, Debug, PartialEq, Eq)]
enum RouteSegment {
    /// Literal static path segment.
    Literal(String),
    /// Single-segment named capture (`{param}`).
    Capture(String),
    /// Terminal multi-segment wildcard capture (`*traverse`, `*subpath`, `{*name}`).
    Wildcard(String),
}

/// Compiled reversible route registration.
#[derive(Clone, Debug)]
struct CompiledRoute {
    route_id: u32,
    flags: u32,
    /// `None` matches any HTTP method (`"*"`).
    method: Option<Method>,
    segments: Vec<RouteSegment>,
    normalized_signature: String,
}

impl CompiledRoute {
    /// Whether this route handles `WebSocket` upgrades.
    #[must_use]
    const fn is_websocket(&self) -> bool {
        (self.flags & ROUTE_FLAG_WEBSOCKET) != 0
    }

    /// Whether this route allows trailing traversal segments (`*traverse`).
    #[must_use]
    const fn allows_traverse(&self) -> bool {
        (self.flags & ROUTE_FLAG_TRAVERSE) != 0
    }
}

/// Validate a capture identifier (`[A-Za-z0-9_]+`).
#[must_use]
fn is_valid_capture_name(name: &str) -> bool {
    !name.is_empty()
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
}

/// Parse and validate a route pattern into compiled segments and normalized conflict signature.
fn compile_route_pattern(pattern: &str) -> Result<(Vec<RouteSegment>, String), MandrillStatus> {
    if !pattern.starts_with('/') || pattern.contains(['?', '#', '\0']) {
        return Err(MandrillStatus::InvalidArg);
    }
    if pattern == "/" {
        return Ok((Vec::new(), "/".to_owned()));
    }

    let trimmed = pattern.trim_start_matches('/');
    let raw_segments: Vec<&str> = trimmed.split('/').collect();
    let mut compiled = Vec::with_capacity(raw_segments.len());
    let mut seen_captures = BTreeSet::new();
    let mut signature = String::new();

    for (idx, &seg) in raw_segments.iter().enumerate() {
        let is_last = idx + 1 == raw_segments.len();
        if seg.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        signature.push('/');
        if let Some(rest) = seg.strip_prefix('*') {
            if !is_last || !is_valid_capture_name(rest) || !seen_captures.insert(rest.to_owned()) {
                return Err(MandrillStatus::InvalidArg);
            }
            compiled.push(RouteSegment::Wildcard(rest.to_owned()));
            signature.push_str("{*}");
        } else if let Some(inner) = seg.strip_prefix('{').and_then(|s| s.strip_suffix('}')) {
            if let Some(wild_name) = inner.strip_prefix('*') {
                if !is_last
                    || !is_valid_capture_name(wild_name)
                    || !seen_captures.insert(wild_name.to_owned())
                {
                    return Err(MandrillStatus::InvalidArg);
                }
                compiled.push(RouteSegment::Wildcard(wild_name.to_owned()));
                signature.push_str("{*}");
            } else {
                if !is_valid_capture_name(inner) || !seen_captures.insert(inner.to_owned()) {
                    return Err(MandrillStatus::InvalidArg);
                }
                compiled.push(RouteSegment::Capture(inner.to_owned()));
                signature.push_str("{}");
            }
        } else {
            if seg.contains(['{', '}', '*']) {
                return Err(MandrillStatus::InvalidArg);
            }
            let literal_path = format!("/{seg}");
            Route::validate_literal(&literal_path).map_err(|_| MandrillStatus::InvalidArg)?;
            compiled.push(RouteSegment::Literal(seg.to_owned()));
            signature.push_str(seg);
        }
    }

    Ok((compiled, signature))
}

/// Percent-decode a slice of trailing wildcard path segments joined by `/`.
fn decode_wildcard_tail(tail: &[&str]) -> Option<String> {
    let mut joined = String::new();
    for (idx, raw) in tail.iter().enumerate() {
        let decoded = percent_decode_str(raw).decode_utf8().ok()?;
        if idx > 0 {
            joined.push('/');
        }
        joined.push_str(&decoded);
    }
    Some(joined)
}

/// Match a normalized request path against one [`CompiledRoute`], percent-decoding captures strictly.
fn match_route_segments(route: &CompiledRoute, path: &str) -> Option<Vec<(String, String)>> {
    let trimmed = path.strip_prefix('/')?;
    let path_segs: Vec<&str> = if trimmed.is_empty() {
        Vec::new()
    } else {
        trimmed.split('/').collect()
    };

    let mut captures = Vec::new();
    let mut p_idx = 0_usize;

    for seg in &route.segments {
        match seg {
            RouteSegment::Literal(expected) => {
                let actual = *path_segs.get(p_idx)?;
                if actual != expected {
                    return None;
                }
                p_idx += 1;
            }
            RouteSegment::Capture(name) => {
                let raw = *path_segs.get(p_idx)?;
                if raw.is_empty() {
                    return None;
                }
                let decoded = percent_decode_str(raw).decode_utf8().ok()?;
                captures.push((name.clone(), decoded.into_owned()));
                p_idx += 1;
            }
            RouteSegment::Wildcard(name) => {
                let tail = path_segs.get(p_idx..).unwrap_or(&[]);
                let joined = decode_wildcard_tail(tail)?;
                captures.push((name.clone(), joined));
                return Some(captures);
            }
        }
    }

    if p_idx == path_segs.len() {
        return Some(captures);
    }

    if route.allows_traverse() {
        let tail = path_segs.get(p_idx..).unwrap_or(&[]);
        let joined = decode_wildcard_tail(tail)?;
        captures.push(("traverse".to_owned(), joined));
        return Some(captures);
    }

    None
}

/// Ordered Layer-1 `Pipeline` stage entry registered from the single `Configurator`.
#[derive(Clone, Debug)]
struct PipelineStageEntry {
    order: u32,
    seq: u64,
    stage_name: String,
    key: String,
    value: String,
}

/// Decode a raw C-ABI pipeline phase discriminant into [`MandrillPipelinePhase`].
#[must_use]
const fn decode_pipeline_phase(raw: u32) -> Option<MandrillPipelinePhase> {
    match raw {
        0 => Some(MandrillPipelinePhase::Before),
        1 => Some(MandrillPipelinePhase::Preconditions),
        2 => Some(MandrillPipelinePhase::After),
        3 => Some(MandrillPipelinePhase::OnExit),
        _ => None,
    }
}

/// Validate that known built-in Layer-1 stage names are registered in their authoritative phase.
#[must_use]
fn is_valid_stage_phase(phase: MandrillPipelinePhase, stage_name: &str) -> bool {
    match stage_name {
        "csp_nonce" | "locale_extract" | "pinned_localization" | "body_limit" => {
            matches!(phase, MandrillPipelinePhase::Before)
        }
        "etag_preconditions" => matches!(phase, MandrillPipelinePhase::Preconditions),
        "security_headers" => matches!(
            phase,
            MandrillPipelinePhase::Before | MandrillPipelinePhase::After
        ),
        "compression" | "cache_control" | "set_header" | "etag" => {
            matches!(phase, MandrillPipelinePhase::After)
        }
        "metrics" | "audit" | "access_log" => matches!(phase, MandrillPipelinePhase::OnExit),
        _ => true,
    }
}

/// Contiguous immutable request arena funded strictly by [`REGION_SERVER`].
///
/// All request head slices, header pairs, decoded route captures, and request body bytes live
/// inside one pinned regional [`Buffer<'static>`], guaranteeing zero dangling [`BorrowedSlice`]
/// views while the request handle is active and zero leaks once released.
struct RequestArena {
    buffer: Option<Buffer<'static>>,
    method: Range<usize>,
    path: Range<usize>,
    query: Range<usize>,
    csp_nonce: Range<usize>,
    locale_tag: Range<usize>,
    headers: Vec<(Range<usize>, Range<usize>)>,
    captures: Vec<(Range<usize>, Range<usize>)>,
    body: Range<usize>,
}

/// Input slices packed into a [`RequestArena`] inside [`REGION_SERVER`].
struct ArenaInputs<'a> {
    method: &'a str,
    path: &'a str,
    query: &'a str,
    csp_nonce: &'a str,
    locale_tag: &'a str,
    headers: &'a [(String, String)],
    captures: &'a [(String, String)],
    body: &'a [u8],
}

impl RequestArena {
    /// Allocate ONE exact-fit [`Buffer`] in [`REGION_SERVER`] and pack all immutable request data.
    fn pack(memory: &Memory<'static>, input: &ArenaInputs<'_>) -> Result<Self, MandrillStatus> {
        let mut total = input
            .method
            .len()
            .checked_add(input.path.len())
            .and_then(|v| v.checked_add(input.query.len()))
            .and_then(|v| v.checked_add(input.csp_nonce.len()))
            .and_then(|v| v.checked_add(input.locale_tag.len()))
            .and_then(|v| v.checked_add(input.body.len()))
            .ok_or(MandrillStatus::MemoryUnderbudget)?;

        for (name, val) in input.headers {
            total = total
                .checked_add(name.len())
                .and_then(|v| v.checked_add(val.len()))
                .ok_or(MandrillStatus::MemoryUnderbudget)?;
        }
        for (name, val) in input.captures {
            total = total
                .checked_add(name.len())
                .and_then(|v| v.checked_add(val.len()))
                .ok_or(MandrillStatus::MemoryUnderbudget)?;
        }

        let mut buf = memory
            .buffer(REGION_SERVER, Bytes::new(total))
            .map_err(map_memory_error)?;

        let method = append_range(&mut buf, input.method.as_bytes())?;
        let path = append_range(&mut buf, input.path.as_bytes())?;
        let query = append_range(&mut buf, input.query.as_bytes())?;
        let csp_nonce = append_range(&mut buf, input.csp_nonce.as_bytes())?;
        let locale_tag = append_range(&mut buf, input.locale_tag.as_bytes())?;

        let mut headers = Vec::with_capacity(input.headers.len());
        for (name, val) in input.headers {
            let n_range = append_range(&mut buf, name.as_bytes())?;
            let v_range = append_range(&mut buf, val.as_bytes())?;
            headers.push((n_range, v_range));
        }

        let mut captures = Vec::with_capacity(input.captures.len());
        for (name, val) in input.captures {
            let n_range = append_range(&mut buf, name.as_bytes())?;
            let v_range = append_range(&mut buf, val.as_bytes())?;
            captures.push((n_range, v_range));
        }

        let body = append_range(&mut buf, input.body)?;

        Ok(Self {
            buffer: Some(buf),
            method,
            path,
            query,
            csp_nonce,
            locale_tag,
            headers,
            captures,
            body,
        })
    }

    /// Borrow a sub-slice from the pinned regional buffer as a zero-copy [`BorrowedSlice`].
    #[must_use]
    fn borrowed(&self, range: &Range<usize>) -> BorrowedSlice<u8> {
        self.bytes(range).map_or(
            BorrowedSlice {
                data: core::ptr::null(),
                length: 0,
            },
            BorrowedSlice::from_slice,
        )
    }

    /// Borrow a raw byte slice for `range` inside the pinned regional buffer.
    #[must_use]
    fn bytes(&self, range: &Range<usize>) -> Option<&[u8]> {
        self.buffer
            .as_ref()
            .and_then(|buf| buf.as_slice().get(range.clone()))
    }

    /// Borrow `UTF-8` string for `range` inside the pinned regional buffer.
    #[must_use]
    fn as_str(&self, range: &Range<usize>) -> &str {
        self.bytes(range)
            .and_then(|b| std::str::from_utf8(b).ok())
            .unwrap_or("")
    }

    /// Lookup the first request header matching `target_name` (ASCII case-insensitive).
    #[must_use]
    fn find_header(&self, target_name: &str) -> Option<&str> {
        for (n_range, v_range) in &self.headers {
            if self.as_str(n_range).eq_ignore_ascii_case(target_name) {
                return Some(self.as_str(v_range));
            }
        }
        None
    }
}

/// Append `bytes` into `buf` and return the half-open byte range written.
fn append_range(buf: &mut Buffer<'static>, bytes: &[u8]) -> Result<Range<usize>, MandrillStatus> {
    let start = buf.len();
    if !bytes.is_empty() {
        buf.extend_from_slice(bytes).map_err(map_memory_error)?;
    }
    let end = buf.len();
    Ok(start..end)
}

/// Chunked stream message transferred from SBCL worker into a Tokio connection task.
enum StreamMessage {
    Chunk(Vec<u8>),
    Finish,
}

/// Outbound RFC 6455 `WebSocket` message queued from host workers into a live connection task.
enum WsOutboundMessage {
    Text(String),
    #[allow(dead_code)]
    Binary(Vec<u8>),
    Close(u16, String),
}

/// Finite prepared HTTP response delivered over a live connection oneshot channel.
struct PreparedHttpResponse {
    status_code: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
    suppress_body: bool,
}

/// Reply payload delivered from [`HttpServerState`] to an awaiting Tokio connection task.
enum LiveReply {
    Finite(PreparedHttpResponse),
    Stream {
        status_code: u16,
        headers: Vec<(String, String)>,
        rx: mpsc::UnboundedReceiver<StreamMessage>,
    },
    WebSocketUpgrade {
        status_code: u16,
        headers: Vec<(String, String)>,
        rx: mpsc::UnboundedReceiver<WsOutboundMessage>,
    },
}

/// Response settlement channel attached to an active request handle.
enum RequestSink {
    LivePending(oneshot::Sender<LiveReply>),
    LiveStreaming(mpsc::UnboundedSender<StreamMessage>),
    SyntheticPending,
    SyntheticStreaming {
        status_code: u16,
        headers: Vec<(String, String)>,
        body: Vec<u8>,
    },
}

/// Active inbound HTTP or `WebSocket` request tracked inside [`HttpServerState`].
struct ActiveRequest {
    request_id: u64,
    route_id: u32,
    is_websocket: bool,
    secure_transport: bool,
    trace_id_hi: u64,
    trace_id_lo: u64,
    nonce: Option<ResponseNonce>,
    arena: RequestArena,
    sink: RequestSink,
}

/// Active TCP listener control handle stored while the HTTP server is listening.
struct ActiveListener {
    shutdown_tx: watch::Sender<bool>,
    accept_handle: JoinHandle<()>,
    rt_owner: RuntimeOwner,
}

/// Synchronized state owned inside [`HttpServerState`].
struct HttpServerInner {
    routes: Vec<CompiledRoute>,
    route_ids: BTreeSet<u32>,
    route_names: BTreeMap<String, usize>,
    pipeline_before: Vec<PipelineStageEntry>,
    pipeline_preconditions: Vec<PipelineStageEntry>,
    pipeline_after: Vec<PipelineStageEntry>,
    pipeline_on_exit: Vec<PipelineStageEntry>,
    next_stage_seq: u64,
    next_request_id: u64,
    active_requests: BTreeMap<u64, ActiveRequest>,
    ws_sessions: BTreeMap<u64, mpsc::UnboundedSender<WsOutboundMessage>>,
    completed_synthetic: BTreeMap<u64, SyntheticResponse>,
    listener: Option<ActiveListener>,
    closed: bool,
}

/// Shared context passed into accepted Tokio connection tasks.
struct ConnectionContext {
    env: Arc<MandrillRuntimeEnv>,
    inner: Arc<Mutex<HttpServerInner>>,
    web: Option<Arc<WebSubsystemState>>,
    event_payloads: Arc<EventPayloadStore>,
    on_exit_executions: Arc<AtomicU64>,
}

/// Parsed inbound `HTTP/1.1` request before Layer-1 stage execution.
struct ParsedInboundRequest {
    method: Method,
    path: String,
    query: String,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
    is_websocket: bool,
    secure_transport: bool,
}

/// Result of running Layer-1 `Before` + `Preconditions` stages on an inbound request.
enum Layer1Decision {
    /// Request passed Layer-1 checks and is ready for [`EventRing`] dispatch.
    Admit {
        route_id: u32,
        trace_id_hi: u64,
        trace_id_lo: u64,
        nonce: Option<ResponseNonce>,
        locale_tag: String,
        captures: Vec<(String, String)>,
    },
    /// Layer-1 short-circuited the request (e.g., `304 Not Modified` or `413 Payload Too Large`).
    ShortCircuit(PreparedHttpResponse),
}

/// Layer-1 `HTTP/1.1` + `WebSocket` server, reversible route registry, ordered `Pipeline`
/// executor, and in-process synthetic request harness funded strictly by [`REGION_SERVER`].
pub struct HttpServerState {
    memory: Memory<'static>,
    web: Option<Arc<WebSubsystemState>>,
    event_payloads: Arc<EventPayloadStore>,
    inner: Arc<Mutex<HttpServerInner>>,
    on_exit_executions: Arc<AtomicU64>,
}

impl HttpServerState {
    /// Construct a new [`HttpServerState`] funded by [`REGION_SERVER`].
    #[must_use]
    pub(crate) fn new(
        memory: Memory<'static>,
        web: Option<Arc<WebSubsystemState>>,
        event_payloads: Arc<EventPayloadStore>,
    ) -> Self {
        Self {
            memory,
            web,
            event_payloads,
            inner: Arc::new(Mutex::new(HttpServerInner {
                routes: Vec::new(),
                route_ids: BTreeSet::new(),
                route_names: BTreeMap::new(),
                pipeline_before: Vec::new(),
                pipeline_preconditions: Vec::new(),
                pipeline_after: Vec::new(),
                pipeline_on_exit: Vec::new(),
                next_stage_seq: 1,
                next_request_id: 1,
                active_requests: BTreeMap::new(),
                ws_sessions: BTreeMap::new(),
                completed_synthetic: BTreeMap::new(),
                listener: None,
                closed: false,
            })),
            on_exit_executions: Arc::new(AtomicU64::new(0)),
        }
    }

    /// Register a declarative reversible route from the single `Configurator`.
    ///
    /// Rejects duplicate IDs, duplicate names, or conflicting `(method, pattern)` registrations
    /// with [`MandrillStatus::Conflict`].
    ///
    /// # Safety
    /// Every [`BorrowedSlice`] inside `spec` must point to valid readable bytes for this call.
    pub(crate) unsafe fn register_route(
        &self,
        spec: &MandrillRouteSpec,
    ) -> Result<(), MandrillStatus> {
        if spec.route_id == 0 || (spec.flags & !ROUTE_KNOWN_FLAGS) != 0 {
            return Err(MandrillStatus::InvalidArg);
        }
        // SAFETY: caller guarantees `spec` slices are readable for their declared lengths.
        let name = unsafe { spec.name.as_slice() }
            .map_err(|_| MandrillStatus::InvalidArg)
            .and_then(|b| std::str::from_utf8(b).map_err(|_| MandrillStatus::InvalidArg))?;
        // SAFETY: caller guarantees `spec` slices are readable for their declared lengths.
        let pattern = unsafe { spec.pattern.as_slice() }
            .map_err(|_| MandrillStatus::InvalidArg)
            .and_then(|b| std::str::from_utf8(b).map_err(|_| MandrillStatus::InvalidArg))?;
        // SAFETY: caller guarantees `spec` slices are readable for their declared lengths.
        let method_raw = unsafe { spec.method.as_slice() }
            .map_err(|_| MandrillStatus::InvalidArg)
            .and_then(|b| std::str::from_utf8(b).map_err(|_| MandrillStatus::InvalidArg))?;

        self.register_route_parts(spec.route_id, spec.flags, name, pattern, method_raw)
    }

    /// Validated route registration logic shared by FFI and internal callers.
    fn register_route_parts(
        &self,
        route_id: u32,
        flags: u32,
        name: &str,
        pattern: &str,
        method_raw: &str,
    ) -> Result<(), MandrillStatus> {
        if name.is_empty() || name.bytes().any(|b| b <= 0x1F || b == 0x7F) {
            return Err(MandrillStatus::InvalidArg);
        }
        let method = if method_raw.trim() == "*" {
            None
        } else {
            let upper = method_raw.trim().to_ascii_uppercase();
            let parsed =
                Method::from_bytes(upper.as_bytes()).map_err(|_| MandrillStatus::InvalidArg)?;
            Some(parsed)
        };

        let (segments, normalized_signature) = compile_route_pattern(pattern)?;
        let is_ws = (flags & ROUTE_FLAG_WEBSOCKET) != 0;

        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        if guard.closed {
            return Err(MandrillStatus::Closed);
        }
        if guard.route_ids.contains(&route_id) || guard.route_names.contains_key(name) {
            return Err(MandrillStatus::Conflict);
        }
        for existing in &guard.routes {
            let methods_overlap = existing
                .method
                .as_ref()
                .zip(method.as_ref())
                .is_none_or(|(lhs, rhs)| lhs == rhs);
            if methods_overlap
                && existing.is_websocket() == is_ws
                && existing.normalized_signature == normalized_signature
            {
                return Err(MandrillStatus::Conflict);
            }
        }

        let index = guard.routes.len();
        guard.routes.push(CompiledRoute {
            route_id,
            flags,
            method,
            segments,
            normalized_signature,
        });
        guard.route_ids.insert(route_id);
        guard.route_names.insert(name.to_owned(), index);
        drop(guard);
        Ok(())
    }

    /// Generate an RFC 3986 percent-encoded URL for registered `route_name` using the exact
    /// `SEGMENT` [`AsciiSet`] from `crates/effect_server/src/route.rs`.
    pub(crate) fn reverse_url(
        &self,
        route_name: &str,
        params: &[(&str, &str)],
        query: &[(&str, &str)],
        anchor: Option<&str>,
        authority: Option<&ReverseUrlAuthority<'_>>,
    ) -> Result<String, MandrillStatus> {
        let route = {
            let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            let &idx = guard
                .route_names
                .get(route_name)
                .ok_or(MandrillStatus::NotFound)?;
            guard.routes.get(idx).cloned().ok_or(MandrillStatus::NotFound)?
        };

        let mut url = String::new();
        if let Some(auth) = authority {
            write_authority_prefix(&mut url, auth)?;
        }

        write_route_path(&mut url, &route, params)?;

        if !query.is_empty() {
            url.push('?');
            for (idx, (k, v)) in query.iter().enumerate() {
                if idx > 0 {
                    url.push('&');
                }
                url.extend(utf8_percent_encode(k, QUERY_PART));
                url.push('=');
                url.extend(utf8_percent_encode(v, QUERY_PART));
            }
        }

        if let Some(frag) = anchor
            && !frag.is_empty()
        {
            url.push('#');
            url.extend(utf8_percent_encode(frag, FRAGMENT));
        }

        Ok(url)
    }

    /// Register an ordered Layer-1 `Pipeline` stage (`Before`, `Preconditions`, `After`, `OnExit`).
    ///
    /// Rejects duplicate conflicting `(phase, stage_name, key)` entries or incompatible phase
    /// placements with [`MandrillStatus::Conflict`].
    ///
    /// # Safety
    /// Every [`BorrowedSlice`] inside `spec` must point to valid readable bytes for this call.
    pub(crate) unsafe fn register_pipeline_stage(
        &self,
        spec: &MandrillPipelineStageSpec,
    ) -> Result<(), MandrillStatus> {
        let phase = decode_pipeline_phase(spec.phase).ok_or(MandrillStatus::InvalidArg)?;
        // SAFETY: caller guarantees `spec` slices are readable for their declared lengths.
        let stage_name = unsafe { spec.stage_name.as_slice() }
            .map_err(|_| MandrillStatus::InvalidArg)
            .and_then(|b| std::str::from_utf8(b).map_err(|_| MandrillStatus::InvalidArg))?;
        // SAFETY: caller guarantees `spec` slices are readable for their declared lengths.
        let key = unsafe { spec.key.as_slice() }
            .map_err(|_| MandrillStatus::InvalidArg)
            .and_then(|b| std::str::from_utf8(b).map_err(|_| MandrillStatus::InvalidArg))?;
        // SAFETY: caller guarantees `spec` slices are readable for their declared lengths.
        let value = unsafe { spec.value.as_slice() }
            .map_err(|_| MandrillStatus::InvalidArg)
            .and_then(|b| std::str::from_utf8(b).map_err(|_| MandrillStatus::InvalidArg))?;

        self.register_pipeline_stage_parts(phase, spec.order, stage_name, key, value)
    }

    /// Validated pipeline stage registration shared by FFI and internal callers.
    fn register_pipeline_stage_parts(
        &self,
        phase: MandrillPipelinePhase,
        order: u32,
        stage_name: &str,
        key: &str,
        value: &str,
    ) -> Result<(), MandrillStatus> {
        let name_trimmed = stage_name.trim();
        if name_trimmed.is_empty()
            || name_trimmed.bytes().any(|b| b <= 0x20 || b == 0x7F)
            || key.bytes().any(|b| matches!(b, 0 | b'\r' | b'\n'))
            || value.bytes().any(|b| matches!(b, 0 | b'\r' | b'\n'))
        {
            return Err(MandrillStatus::InvalidArg);
        }
        if !is_valid_stage_phase(phase, name_trimmed) {
            return Err(MandrillStatus::Conflict);
        }
        validate_stage_parameters(name_trimmed, key, value)?;

        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        if guard.closed {
            return Err(MandrillStatus::Closed);
        }

        let normalized_key = if name_trimmed == "set_header"
            || (!key.is_empty()
                && matches!(
                    phase,
                    MandrillPipelinePhase::Before | MandrillPipelinePhase::After
                )) {
            key.to_ascii_lowercase()
        } else {
            key.to_owned()
        };

        // Composite Stage: `"security_headers"` registered in `Before` atomically wires
        // `csp_nonce` on `Before` + `security_headers` on `After` at the exact same `order`.
        if phase == MandrillPipelinePhase::Before && name_trimmed == "security_headers" {
            let result =
                register_composite_security_headers(&mut guard, order, normalized_key, value);
            drop(guard);
            return result;
        }

        // Alias Stage: `"pinned_localization"` on `Before` maps natively to `"locale_extract"`.
        let effective_name = if phase == MandrillPipelinePhase::Before
            && name_trimmed == "pinned_localization"
        {
            "locale_extract"
        } else {
            name_trimmed
        };

        let seq = guard.next_stage_seq;
        guard.next_stage_seq = guard
            .next_stage_seq
            .checked_add(1)
            .ok_or(MandrillStatus::InternalDefect)?;

        let bucket = match phase {
            MandrillPipelinePhase::Before => &mut guard.pipeline_before,
            MandrillPipelinePhase::Preconditions => &mut guard.pipeline_preconditions,
            MandrillPipelinePhase::After => &mut guard.pipeline_after,
            MandrillPipelinePhase::OnExit => &mut guard.pipeline_on_exit,
        };
        if bucket
            .iter()
            .any(|s| s.stage_name == effective_name && s.key == normalized_key)
        {
            return Err(MandrillStatus::Conflict);
        }
        bucket.push(PipelineStageEntry {
            order,
            seq,
            stage_name: effective_name.to_owned(),
            key: normalized_key,
            value: value.to_owned(),
        });
        bucket.sort_by_key(|entry| (entry.order, entry.seq));
        drop(guard);
        Ok(())
    }

    /// Bind a `tokio::net::TcpListener` on `bind_addr` and spawn the zero-callback `HTTP/1.1`
    /// accept loop on the caller's Tokio [`RuntimeOwner`].
    pub(crate) fn start_listener(
        &self,
        env: Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        bind_addr: SocketAddr,
    ) -> Result<SocketAddr, MandrillStatus> {
        {
            let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            if guard.closed {
                return Err(MandrillStatus::Closed);
            }
            if guard.listener.is_some() {
                return Err(MandrillStatus::Conflict);
            }
        }

        let listener = rt_owner
            .block_on(TcpListener::bind(bind_addr))
            .map_err(|_| MandrillStatus::IoError)?;
        let local_addr = listener.local_addr().map_err(|_| MandrillStatus::IoError)?;

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let retained_rt = rt_owner.try_clone().map_err(map_memory_error)?;
        let memory_clone = self.memory.try_clone().map_err(map_memory_error)?;
        let conn_ctx = Arc::new(ConnectionContext {
            env,
            inner: Arc::clone(&self.inner),
            web: self.web.clone(),
            event_payloads: Arc::clone(&self.event_payloads),
            on_exit_executions: Arc::clone(&self.on_exit_executions),
        });

        let accept_handle =
            rt_owner.spawn(run_accept_loop(listener, memory_clone, conn_ctx, shutdown_rx));

        {
            let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            if guard.closed || guard.listener.is_some() {
                let is_closed = guard.closed;
                drop(guard);
                let _ = shutdown_tx.send(true);
                accept_handle.abort();
                return Err(if is_closed {
                    MandrillStatus::Closed
                } else {
                    MandrillStatus::Conflict
                });
            }
            guard.listener = Some(ActiveListener {
                shutdown_tx,
                accept_handle,
                rt_owner: retained_rt,
            });
        }

        Ok(local_addr)
    }

    /// Inject an in-process synthetic HTTP request executing the full Layer-1 `Before` +
    /// `Preconditions` stages and pushing [`MandrillEventKind::HttpRequest`] (or `WsConnect`)
    /// onto [`EventRing`] with zero TCP ports.
    pub(crate) fn inject_synthetic_request(
        &self,
        env: &MandrillRuntimeEnv,
        method: &str,
        path: &str,
        query: &str,
        headers: &[(&str, &str)],
        body: &[u8],
    ) -> Result<u64, MandrillStatus> {
        if !path.starts_with('/') || path.contains('\0') {
            return Err(MandrillStatus::InvalidArg);
        }
        let parsed_method = Method::from_bytes(method.trim().to_ascii_uppercase().as_bytes())
            .map_err(|_| MandrillStatus::InvalidArg)?;
        let owned_headers: Vec<(String, String)> = headers
            .iter()
            .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
            .collect();
        let is_websocket = is_websocket_upgrade(&parsed_method, &owned_headers);
        let secure_transport = has_https_forwarded_proto(&owned_headers);

        let mut inbound = ParsedInboundRequest {
            method: parsed_method,
            path: path.to_owned(),
            query: query.to_owned(),
            headers: owned_headers,
            body: body.to_vec(),
            is_websocket,
            secure_transport,
        };

        if let Some(web) = &self.web {
            web.record_http_request_started();
        }

        let req_id = self.allocate_request_id()?;
        let decision = run_layer1_inbound(&self.inner, self.web.as_deref(), &mut inbound)?;

        match decision {
            Layer1Decision::ShortCircuit(short_resp) => {
                run_on_exit_stages(
                    &self.inner,
                    self.web.as_deref(),
                    &self.on_exit_executions,
                );
                let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
                guard.completed_synthetic.insert(
                    req_id,
                    SyntheticResponse {
                        status_code: short_resp.status_code,
                        headers: short_resp.headers,
                        body: if short_resp.suppress_body {
                            Vec::new()
                        } else {
                            short_resp.body
                        },
                    },
                );
                drop(guard);
                Ok(req_id)
            }
            Layer1Decision::Admit {
                route_id,
                trace_id_hi,
                trace_id_lo,
                nonce,
                locale_tag,
                captures,
            } => self.admit_synthetic_request(
                env,
                req_id,
                &inbound,
                AdmittedMeta {
                    route_id,
                    trace_id_hi,
                    trace_id_lo,
                    nonce,
                    locale_tag,
                    captures,
                },
            ),
        }
    }

    /// Pack and register an admitted synthetic request in [`REGION_SERVER`] and push onto [`EventRing`].
    fn admit_synthetic_request(
        &self,
        env: &MandrillRuntimeEnv,
        req_id: u64,
        inbound: &ParsedInboundRequest,
        meta: AdmittedMeta,
    ) -> Result<u64, MandrillStatus> {
        let nonce_str = meta.nonce.as_ref().map_or("", ResponseNonce::as_str);
        let arena = RequestArena::pack(
            &self.memory,
            &ArenaInputs {
                method: inbound.method.as_str(),
                path: &inbound.path,
                query: &inbound.query,
                csp_nonce: nonce_str,
                locale_tag: &meta.locale_tag,
                headers: &inbound.headers,
                captures: &meta.captures,
                body: &inbound.body,
            },
        )?;

        {
            let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            if guard.closed {
                return Err(MandrillStatus::Closed);
            }
            guard.active_requests.insert(
                req_id,
                ActiveRequest {
                    request_id: req_id,
                    route_id: meta.route_id,
                    is_websocket: inbound.is_websocket,
                    secure_transport: inbound.secure_transport,
                    trace_id_hi: meta.trace_id_hi,
                    trace_id_lo: meta.trace_id_lo,
                    nonce: meta.nonce,
                    arena,
                    sink: RequestSink::SyntheticPending,
                },
            );
        }

        let event = build_inbound_event(
            req_id,
            meta.route_id,
            inbound.is_websocket,
            meta.trace_id_hi,
            meta.trace_id_lo,
        );
        let push_status = push_event_sync_now(env, event);
        if push_status != MandrillStatus::Ok {
            let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            guard.active_requests.remove(&req_id);
            drop(guard);
            run_on_exit_stages(&self.inner, self.web.as_deref(), &self.on_exit_executions);
            return Err(push_status);
        }
        Ok(req_id)
    }

    /// Peek the completed [`SyntheticResponse`] for `req_id`, invoke `f`, and remove it ONLY
    /// when `f` returns [`MandrillStatus::Ok`] (supporting non-destructive two-phase sizing).
    pub(crate) fn with_synthetic_response(
        &self,
        req_id: u64,
        f: impl FnOnce(&SyntheticResponse) -> MandrillStatus,
    ) -> MandrillStatus {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let status = guard
            .completed_synthetic
            .get(&req_id)
            .map_or(MandrillStatus::NotFound, f);
        if status == MandrillStatus::Ok {
            let _ = guard.completed_synthetic.remove(&req_id);
        }
        drop(guard);
        status
    }

    /// Borrow the zero-copy [`MandrillHttpRequestHead`] for an active request handle.
    pub(crate) fn request_head(
        &self,
        req_id: u64,
    ) -> Result<MandrillHttpRequestHead, MandrillStatus> {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let head = guard
            .active_requests
            .get(&req_id)
            .ok_or(MandrillStatus::NotFound)
            .and_then(|req| {
                let header_count = u32::try_from(req.arena.headers.len())
                    .map_err(|_| MandrillStatus::InternalDefect)?;
                Ok(MandrillHttpRequestHead {
                    request_id: req.request_id,
                    route_id: req.route_id,
                    header_count,
                    method: req.arena.borrowed(&req.arena.method),
                    path: req.arena.borrowed(&req.arena.path),
                    query: req.arena.borrowed(&req.arena.query),
                    csp_nonce: req.arena.borrowed(&req.arena.csp_nonce),
                    locale_tag: req.arena.borrowed(&req.arena.locale_tag),
                    trace_id_hi: req.trace_id_hi,
                    trace_id_lo: req.trace_id_lo,
                })
            });
        drop(guard);
        head
    }

    /// Borrow header `index` of active request `req_id` as a zero-copy [`MandrillHeaderPair`].
    pub(crate) fn request_header(
        &self,
        req_id: u64,
        index: u32,
    ) -> Result<MandrillHeaderPair, MandrillStatus> {
        let idx = usize::try_from(index).map_err(|_| MandrillStatus::InvalidArg)?;
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let pair = guard
            .active_requests
            .get(&req_id)
            .and_then(|req| {
                req.arena.headers.get(idx).map(|(name_range, val_range)| {
                    MandrillHeaderPair {
                        name: req.arena.borrowed(name_range),
                        value: req.arena.borrowed(val_range),
                    }
                })
            })
            .ok_or(MandrillStatus::NotFound);
        drop(guard);
        pair
    }

    /// Borrow decoded route capture `name` of active request `req_id`.
    pub(crate) fn request_capture(
        &self,
        req_id: u64,
        name: &str,
    ) -> Result<BorrowedSlice<u8>, MandrillStatus> {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let found = guard
            .active_requests
            .get(&req_id)
            .and_then(|req| {
                req.arena
                    .captures
                    .iter()
                    .find(|(k_range, _)| req.arena.as_str(k_range) == name)
                    .map(|(_, v_range)| req.arena.borrowed(v_range))
            })
            .ok_or(MandrillStatus::NotFound);
        drop(guard);
        found
    }

    /// Borrow the request body bytes of active request `req_id` inside [`REGION_SERVER`].
    pub(crate) fn request_body(&self, req_id: u64) -> Result<BorrowedSlice<u8>, MandrillStatus> {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let body = guard
            .active_requests
            .get(&req_id)
            .map(|req| req.arena.borrowed(&req.arena.body))
            .ok_or(MandrillStatus::NotFound);
        drop(guard);
        body
    }

    /// Pack an entire active HTTP request (`head` + `headers` + `captures` including `*traverse`
    /// + `body`) into one contiguous little-endian binary snapshot in a single lock acquisition.
    pub(crate) fn request_snapshot(&self, req_id: u64) -> Result<Vec<u8>, MandrillStatus> {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(req) = guard.active_requests.get(&req_id) else {
            drop(guard);
            return Err(MandrillStatus::NotFound);
        };
        let method = req.arena.bytes(&req.arena.method).ok_or(MandrillStatus::InternalDefect)?;
        let path = req.arena.bytes(&req.arena.path).ok_or(MandrillStatus::InternalDefect)?;
        let query = req.arena.bytes(&req.arena.query).ok_or(MandrillStatus::InternalDefect)?;
        let csp_nonce = req.arena.bytes(&req.arena.csp_nonce).ok_or(MandrillStatus::InternalDefect)?;
        let locale_tag = req.arena.bytes(&req.arena.locale_tag).ok_or(MandrillStatus::InternalDefect)?;
        let body = req.arena.bytes(&req.arena.body).ok_or(MandrillStatus::InternalDefect)?;

        let header_count = u32::try_from(req.arena.headers.len())
            .map_err(|_| MandrillStatus::InternalDefect)?;
        let capture_count = u32::try_from(req.arena.captures.len())
            .map_err(|_| MandrillStatus::InternalDefect)?;

        let mut total = 28usize
            .checked_add(4 + method.len())
            .and_then(|n| n.checked_add(4 + path.len()))
            .and_then(|n| n.checked_add(4 + query.len()))
            .and_then(|n| n.checked_add(4 + csp_nonce.len()))
            .and_then(|n| n.checked_add(4 + locale_tag.len()))
            .and_then(|n| n.checked_add(4))
            .and_then(|n| n.checked_add(4))
            .and_then(|n| n.checked_add(4 + body.len()))
            .ok_or(MandrillStatus::MemoryUnderbudget)?;
        for (kr, vr) in &req.arena.headers {
            total = total
                .checked_add(8 + kr.len() + vr.len())
                .ok_or(MandrillStatus::MemoryUnderbudget)?;
        }
        for (kr, vr) in &req.arena.captures {
            total = total
                .checked_add(8 + kr.len() + vr.len())
                .ok_or(MandrillStatus::MemoryUnderbudget)?;
        }

        let mut out = Vec::new();
        out.try_reserve_exact(total)
            .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        out.extend_from_slice(&req.request_id.to_le_bytes());
        out.extend_from_slice(&req.route_id.to_le_bytes());
        out.extend_from_slice(&req.trace_id_hi.to_le_bytes());
        out.extend_from_slice(&req.trace_id_lo.to_le_bytes());
        append_len_prefixed(&mut out, method)?;
        append_len_prefixed(&mut out, path)?;
        append_len_prefixed(&mut out, query)?;
        append_len_prefixed(&mut out, csp_nonce)?;
        append_len_prefixed(&mut out, locale_tag)?;
        out.extend_from_slice(&header_count.to_le_bytes());
        for (kr, vr) in &req.arena.headers {
            let kb = req.arena.bytes(kr).ok_or(MandrillStatus::InternalDefect)?;
            let vb = req.arena.bytes(vr).ok_or(MandrillStatus::InternalDefect)?;
            append_len_prefixed(&mut out, kb)?;
            append_len_prefixed(&mut out, vb)?;
        }
        out.extend_from_slice(&capture_count.to_le_bytes());
        for (kr, vr) in &req.arena.captures {
            let kb = req.arena.bytes(kr).ok_or(MandrillStatus::InternalDefect)?;
            let vb = req.arena.bytes(vr).ok_or(MandrillStatus::InternalDefect)?;
            append_len_prefixed(&mut out, kb)?;
            append_len_prefixed(&mut out, vb)?;
        }
        append_len_prefixed(&mut out, body)?;
        drop(guard);
        Ok(out)
    }

    /// Commit a finite HTTP response (or `101 Switching Protocols` upgrade), applying Layer-1
    /// `After` stages (security headers, `ETag` / `304`, optional `zstd` compression) and
    /// releasing the request's [`REGION_SERVER`] arena.
    ///
    /// # Safety
    /// `head.headers_ptr` and `head.content_type` must be valid readable slices for this call.
    pub(crate) unsafe fn commit_response(
        &self,
        req_id: u64,
        head: &MandrillHttpResponseHead,
        body: &[u8],
    ) -> Result<(), MandrillStatus> {
        // SAFETY: caller guarantees `head` header array and slices are valid for this call.
        let (status_code, content_type, caller_headers) = unsafe { extract_response_head(head)? };

        let (active, after_stages) = {
            let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            let stages = guard.pipeline_after.clone();
            let req = guard.active_requests.remove(&req_id);
            drop(guard);
            (req.ok_or(MandrillStatus::NotFound)?, stages)
        };

        let result = self.finish_committed_response(
            active,
            &after_stages,
            status_code,
            &content_type,
            caller_headers,
            body,
        );
        run_on_exit_stages(&self.inner, self.web.as_deref(), &self.on_exit_executions);
        result
    }

    /// Begin a chunked `HTTP/1.1` or `Datastar` SSE response stream from a C-ABI response head.
    ///
    /// # Safety
    /// `head.headers_ptr` and `head.content_type` must be valid readable slices for this call.
    pub(crate) unsafe fn stream_begin(
        &self,
        req_id: u64,
        head: &MandrillHttpResponseHead,
    ) -> Result<(), MandrillStatus> {
        // SAFETY: caller guarantees `head` header array and slices are valid for this call.
        let (status_code, content_type, caller_headers) = unsafe { extract_response_head(head)? };
        let borrowed: Vec<(&str, &str)> = caller_headers
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_str()))
            .collect();
        self.stream_begin_parts(req_id, status_code, head.flags, &content_type, &borrowed)
    }

    /// Begin a chunked `HTTP/1.1` or SSE response stream with safe Rust metadata parts.
    pub(crate) fn stream_begin_parts(
        &self,
        req_id: u64,
        status_code: u16,
        flags: u16,
        content_type: &str,
        headers: &[(&str, &str)],
    ) -> Result<(), MandrillStatus> {
        let status = StatusCode::from_u16(status_code).map_err(|_| MandrillStatus::InvalidArg)?;
        if status.is_informational()
            || matches!(
                status,
                StatusCode::NO_CONTENT | StatusCode::RESET_CONTENT | StatusCode::NOT_MODIFIED
            )
        {
            return Err(MandrillStatus::InvalidArg);
        }

        let mut merged_headers = build_stream_headers(flags, content_type, headers)?;
        let after_stages = {
            let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            guard.pipeline_after.clone()
        };

        let pending_send = {
            let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            let outcome = match guard.active_requests.get_mut(&req_id) {
                None => Err(MandrillStatus::NotFound),
                Some(req) => {
                    if let Err(st) =
                        apply_after_headers(&after_stages, self.web.as_deref(), req, &mut merged_headers)
                    {
                        Err(st)
                    } else {
                        let prev_sink =
                            std::mem::replace(&mut req.sink, RequestSink::SyntheticPending);
                        match prev_sink {
                            RequestSink::LivePending(tx) => {
                                let (chunk_tx, chunk_rx) = mpsc::unbounded_channel();
                                req.sink = RequestSink::LiveStreaming(chunk_tx);
                                Ok(Some((
                                    tx,
                                    LiveReply::Stream {
                                        status_code,
                                        headers: merged_headers,
                                        rx: chunk_rx,
                                    },
                                )))
                            }
                            RequestSink::SyntheticPending => {
                                req.sink = RequestSink::SyntheticStreaming {
                                    status_code,
                                    headers: merged_headers,
                                    body: Vec::new(),
                                };
                                Ok(None)
                            }
                            RequestSink::LiveStreaming(tx) => {
                                req.sink = RequestSink::LiveStreaming(tx);
                                Err(MandrillStatus::Conflict)
                            }
                            RequestSink::SyntheticStreaming {
                                status_code: prev_status,
                                headers: prev_headers,
                                body: prev_body,
                            } => {
                                req.sink = RequestSink::SyntheticStreaming {
                                    status_code: prev_status,
                                    headers: prev_headers,
                                    body: prev_body,
                                };
                                Err(MandrillStatus::Conflict)
                            }
                        }
                    }
                }
            };
            drop(guard);
            outcome?
        };

        if let Some((tx, reply)) = pending_send {
            tx.send(reply).map_err(|_| MandrillStatus::Closed)?;
        }
        Ok(())
    }

    /// Report whether active request `req_id` has already started chunked streaming.
    #[must_use]
    pub(crate) fn is_streaming(&self, req_id: u64) -> bool {
        let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        guard.active_requests.get(&req_id).is_some_and(|req| {
            matches!(
                req.sink,
                RequestSink::LiveStreaming(_) | RequestSink::SyntheticStreaming { .. }
            )
        })
    }

    /// Push one chunk of bytes onto an open streaming HTTP/SSE response.
    pub(crate) fn stream_push_chunk(&self, req_id: u64, bytes: &[u8]) -> Result<(), MandrillStatus> {
        if bytes.is_empty() {
            return Ok(());
        }
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let req = guard
            .active_requests
            .get_mut(&req_id)
            .ok_or(MandrillStatus::NotFound)?;
        match &mut req.sink {
            RequestSink::LiveStreaming(tx) => {
                tx.send(StreamMessage::Chunk(bytes.to_vec()))
                    .map_err(|_| MandrillStatus::Closed)?;
            }
            RequestSink::SyntheticStreaming { body, .. } => {
                body.extend_from_slice(bytes);
            }
            RequestSink::LivePending(_) | RequestSink::SyntheticPending => {
                return Err(MandrillStatus::ProtocolError);
            }
        }
        drop(guard);
        Ok(())
    }

    /// Finish an open streaming HTTP/SSE response and release the request's [`REGION_SERVER`] arena.
    pub(crate) fn stream_finish(&self, req_id: u64) -> Result<(), MandrillStatus> {
        let removed = {
            let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            guard.active_requests.remove(&req_id)
        };
        let req = removed.ok_or(MandrillStatus::NotFound)?;
        let result = match req.sink {
            RequestSink::LiveStreaming(tx) => {
                let _ = tx.send(StreamMessage::Finish);
                Ok(())
            }
            RequestSink::SyntheticStreaming {
                status_code,
                headers,
                body,
            } => {
                let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
                guard.completed_synthetic.insert(
                    req_id,
                    SyntheticResponse {
                        status_code,
                        headers,
                        body,
                    },
                );
                drop(guard);
                Ok(())
            }
            RequestSink::LivePending(_) | RequestSink::SyntheticPending => {
                Err(MandrillStatus::ProtocolError)
            }
        };
        run_on_exit_stages(&self.inner, self.web.as_deref(), &self.on_exit_executions);
        result
    }

    /// Queue an outbound RFC 6455 UTF-8 text frame on an active upgraded `WebSocket` connection.
    pub(crate) fn ws_send_text(&self, conn_id: u64, text: &str) -> Result<(), MandrillStatus> {
        let tx = {
            let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            if guard.closed {
                drop(guard);
                return Err(MandrillStatus::Closed);
            }
            let sender = guard
                .ws_sessions
                .get(&conn_id)
                .cloned()
                .ok_or(MandrillStatus::NotFound);
            drop(guard);
            sender?
        };
        tx.send(WsOutboundMessage::Text(text.to_owned()))
            .map_err(|_| MandrillStatus::Closed)
    }

    /// Queue an outbound RFC 6455 Close frame (`code` + UTF-8 `reason`) on an active `WebSocket`
    /// connection, rejecting forbidden wire status codes or control payloads exceeding 125 bytes.
    pub(crate) fn ws_close(
        &self,
        conn_id: u64,
        code: u16,
        reason: &str,
    ) -> Result<(), MandrillStatus> {
        if !is_valid_ws_close_code(code)
            || reason.len() > WS_MAX_CONTROL_PAYLOAD - WS_CLOSE_CODE_BYTES
        {
            return Err(MandrillStatus::InvalidArg);
        }
        let tx = {
            let guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            if guard.closed {
                drop(guard);
                return Err(MandrillStatus::Closed);
            }
            let sender = guard
                .ws_sessions
                .get(&conn_id)
                .cloned()
                .ok_or(MandrillStatus::NotFound);
            drop(guard);
            sender?
        };
        tx.send(WsOutboundMessage::Close(code, reason.to_owned()))
            .map_err(|_| MandrillStatus::Closed)
    }

    /// Stop any running TCP listener, drop all active requests/channels, and release all
    /// [`REGION_SERVER`] buffers so teardown observes zero leaked bytes.
    pub(crate) fn shutdown(&self) {
        let listener = {
            let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
            guard.closed = true;
            guard.active_requests.clear();
            guard.ws_sessions.clear();
            guard.completed_synthetic.clear();
            guard.listener.take()
        };
        if let Some(ActiveListener {
            shutdown_tx,
            accept_handle,
            rt_owner,
        }) = listener
        {
            let _ = shutdown_tx.send(true);
            accept_handle.abort();
            rt_owner.block_on(async move {
                let _ = accept_handle.await;
            });
            drop(rt_owner);
        }
    }

    /// Allocate a monotonically increasing non-zero request handle ID.
    fn allocate_request_id(&self) -> Result<u64, MandrillStatus> {
        let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        if guard.closed {
            return Err(MandrillStatus::Closed);
        }
        let id = guard.next_request_id;
        guard.next_request_id = guard
            .next_request_id
            .checked_add(1)
            .ok_or(MandrillStatus::InternalDefect)?;
        drop(guard);
        Ok(id)
    }

    /// Finalize a committed response after removing `active` from the active table.
    fn finish_committed_response(
        &self,
        active: ActiveRequest,
        after_stages: &[PipelineStageEntry],
        status_code: u16,
        content_type: &str,
        mut headers: Vec<(String, String)>,
        raw_body: &[u8],
    ) -> Result<(), MandrillStatus> {
        if !content_type.is_empty() && !has_header_ci(&headers, "content-type") {
            headers.push(("content-type".to_owned(), content_type.to_owned()));
        }

        if status_code == StatusCode::SWITCHING_PROTOCOLS.as_u16() && active.is_websocket {
            apply_websocket_upgrade_headers(&active, &mut headers);
            return deliver_websocket_reply(&self.inner, active, status_code, headers);
        }

        apply_after_headers(after_stages, self.web.as_deref(), &active, &mut headers)?;

        let (final_status, final_body, suppress_body) = apply_etag_and_compression(
            after_stages,
            self.web.as_deref(),
            &active,
            status_code,
            &mut headers,
            raw_body,
        );

        match active.sink {
            RequestSink::LivePending(tx) => {
                tx.send(LiveReply::Finite(PreparedHttpResponse {
                    status_code: final_status,
                    headers,
                    body: final_body,
                    suppress_body,
                }))
                .map_err(|_| MandrillStatus::Closed)?;
                Ok(())
            }
            RequestSink::SyntheticPending => {
                let mut guard = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
                guard.completed_synthetic.insert(
                    active.request_id,
                    SyntheticResponse {
                        status_code: final_status,
                        headers,
                        body: if suppress_body { Vec::new() } else { final_body },
                    },
                );
                drop(guard);
                Ok(())
            }
            RequestSink::LiveStreaming(_) | RequestSink::SyntheticStreaming { .. } => {
                Err(MandrillStatus::Conflict)
            }
        }
    }
}

/// Admitted request metadata computed by Layer-1 `Before` + `Preconditions` stages.
struct AdmittedMeta {
    route_id: u32,
    trace_id_hi: u64,
    trace_id_lo: u64,
    nonce: Option<ResponseNonce>,
    locale_tag: String,
    captures: Vec<(String, String)>,
}

/// Atomically register composite `"security_headers"` (`csp_nonce` on `Before` +
/// `security_headers` on `After` at the same `order`).
fn register_composite_security_headers(
    guard: &mut HttpServerInner,
    order: u32,
    normalized_key: String,
    value: &str,
) -> Result<(), MandrillStatus> {
    let before_dup = guard
        .pipeline_before
        .iter()
        .any(|s| s.stage_name == "csp_nonce" && s.key == normalized_key);
    let after_dup = guard
        .pipeline_after
        .iter()
        .any(|s| s.stage_name == "security_headers" && s.key == normalized_key);
    if before_dup || after_dup {
        return Err(MandrillStatus::Conflict);
    }
    let seq_before = guard.next_stage_seq;
    let seq_after = seq_before
        .checked_add(1)
        .ok_or(MandrillStatus::InternalDefect)?;
    guard.next_stage_seq = seq_after
        .checked_add(1)
        .ok_or(MandrillStatus::InternalDefect)?;

    guard.pipeline_before.push(PipelineStageEntry {
        order,
        seq: seq_before,
        stage_name: "csp_nonce".to_owned(),
        key: normalized_key.clone(),
        value: value.to_owned(),
    });
    guard
        .pipeline_before
        .sort_by_key(|entry| (entry.order, entry.seq));

    guard.pipeline_after.push(PipelineStageEntry {
        order,
        seq: seq_after,
        stage_name: "security_headers".to_owned(),
        key: normalized_key,
        value: value.to_owned(),
    });
    guard
        .pipeline_after
        .sort_by_key(|entry| (entry.order, entry.seq));
    Ok(())
}

/// Validate parameters for built-in Layer-1 pipeline stage names.
fn validate_stage_parameters(
    stage_name: &str,
    key: &str,
    value: &str,
) -> Result<(), MandrillStatus> {
    match stage_name {
        "set_header" => {
            if key.is_empty() {
                return Err(MandrillStatus::InvalidArg);
            }
            HeaderName::from_bytes(key.as_bytes()).map_err(|_| MandrillStatus::InvalidArg)?;
            HeaderValue::from_str(value).map_err(|_| MandrillStatus::InvalidArg)?;
        }
        "cache_control" => {
            if value.is_empty() {
                return Err(MandrillStatus::InvalidArg);
            }
            HeaderValue::from_str(value).map_err(|_| MandrillStatus::InvalidArg)?;
        }
        "body_limit" => {
            let parsed = value
                .trim()
                .parse::<u64>()
                .map_err(|_| MandrillStatus::InvalidConfig)?;
            if parsed == 0 {
                return Err(MandrillStatus::InvalidConfig);
            }
        }
        _ => {
            if !key.is_empty() {
                HeaderName::from_bytes(key.as_bytes()).map_err(|_| MandrillStatus::InvalidArg)?;
                HeaderValue::from_str(value).map_err(|_| MandrillStatus::InvalidArg)?;
            }
        }
    }
    Ok(())
}

/// Build validated initial headers for a chunked HTTP/SSE stream response.
fn build_stream_headers(
    flags: u16,
    content_type: &str,
    headers: &[(&str, &str)],
) -> Result<Vec<(String, String)>, MandrillStatus> {
    let mut merged = Vec::with_capacity(headers.len() + 4);
    for &(name, val) in headers {
        HeaderName::from_bytes(name.as_bytes()).map_err(|_| MandrillStatus::ProtocolError)?;
        HeaderValue::from_str(val).map_err(|_| MandrillStatus::ProtocolError)?;
        merged.push((name.to_owned(), val.to_owned()));
    }
    if !content_type.is_empty() && !has_header_ci(&merged, "content-type") {
        HeaderValue::from_str(content_type).map_err(|_| MandrillStatus::ProtocolError)?;
        merged.push(("content-type".to_owned(), content_type.to_owned()));
    } else if (flags & RESPONSE_FLAG_SSE) != 0 && !has_header_ci(&merged, "content-type") {
        merged.push((
            "content-type".to_owned(),
            "text/event-stream; charset=utf-8".to_owned(),
        ));
    }
    if (flags & RESPONSE_FLAG_SSE) != 0 && !has_header_ci(&merged, "cache-control") {
        merged.push(("cache-control".to_owned(), "no-cache".to_owned()));
    }
    Ok(merged)
}

/// Apply Layer-1 `ETag` (`If-None-Match` -> `304`) and optional `zstd` compression to a finite reply.
fn apply_etag_and_compression(
    after_stages: &[PipelineStageEntry],
    web: Option<&WebSubsystemState>,
    active: &ActiveRequest,
    mut status_code: u16,
    headers: &mut Vec<(String, String)>,
    raw_body: &[u8],
) -> (u16, Vec<u8>, bool) {
    let mut final_body = raw_body.to_vec();
    let req_method = active.arena.as_str(&active.arena.method);
    let is_head = req_method.eq_ignore_ascii_case("HEAD");
    let is_get_or_head = req_method.eq_ignore_ascii_case("GET") || is_head;

    let etag_active = web.is_some_and(WebSubsystemState::etag_enabled)
        || after_stages
            .iter()
            .any(|s| s.stage_name == "etag" || s.stage_name == "etag_preconditions");

    if etag_active && status_code == StatusCode::OK.as_u16() {
        let existing_etag = find_header_ci(headers, "etag").map(ToOwned::to_owned);
        let etag = existing_etag.unwrap_or_else(|| {
            let computed = compute_strong_etag(&final_body);
            headers.push(("etag".to_owned(), computed.clone()));
            computed
        });
        if is_get_or_head
            && let Some(inm) = active.arena.find_header("if-none-match")
            && if_none_match_matches(inm, &etag)
        {
            status_code = StatusCode::NOT_MODIFIED.as_u16();
            final_body.clear();
        }
    }

    let compression_active = web.is_some_and(WebSubsystemState::compression_enabled)
        || after_stages.iter().any(|s| s.stage_name == "compression");

    let body_allowed = !matches!(status_code, 100..=199 | 204 | 205 | 304);
    if compression_active
        && body_allowed
        && !is_head
        && !final_body.is_empty()
        && !has_header_ci(headers, "content-encoding")
        && active
            .arena
            .find_header("accept-encoding")
            .is_some_and(accepts_zstd)
        && let Ok(compressed) = zstd::bulk::compress(&final_body, zstd::DEFAULT_COMPRESSION_LEVEL)
        && compressed.len() < final_body.len()
    {
        final_body = compressed;
        headers.push(("content-encoding".to_owned(), "zstd".to_owned()));
        append_vary_token(headers, "Accept-Encoding");
    }

    let suppress_body = is_head || !body_allowed;
    (status_code, final_body, suppress_body)
}

/// Execute registered Layer-1 `OnExit` stages and update `Prometheus` request metrics.
fn run_on_exit_stages(
    inner: &Mutex<HttpServerInner>,
    web: Option<&WebSubsystemState>,
    on_exit_executions: &AtomicU64,
) {
    let stage_count = {
        let guard = inner.lock().unwrap_or_else(PoisonError::into_inner);
        guard.pipeline_on_exit.len()
    };
    if stage_count > 0
        && let Ok(count) = u64::try_from(stage_count)
    {
        on_exit_executions.fetch_add(count, Ordering::Relaxed);
    }
    if let Some(web_state) = web {
        web_state.record_http_request_finished();
    }
}

/// Deliver a `101 Switching Protocols` `WebSocket` handshake response to live or synthetic waiters.
fn deliver_websocket_reply(
    inner: &Mutex<HttpServerInner>,
    active: ActiveRequest,
    status_code: u16,
    headers: Vec<(String, String)>,
) -> Result<(), MandrillStatus> {
    match active.sink {
        RequestSink::LivePending(tx) => {
            let (ws_tx, ws_rx) = mpsc::unbounded_channel();
            {
                let mut guard = inner.lock().unwrap_or_else(PoisonError::into_inner);
                if guard.closed {
                    drop(guard);
                    return Err(MandrillStatus::Closed);
                }
                guard.ws_sessions.insert(active.request_id, ws_tx);
                drop(guard);
            }
            if tx
                .send(LiveReply::WebSocketUpgrade {
                    status_code,
                    headers,
                    rx: ws_rx,
                })
                .is_err()
            {
                let mut guard = inner.lock().unwrap_or_else(PoisonError::into_inner);
                let _ = guard.ws_sessions.remove(&active.request_id);
                drop(guard);
                return Err(MandrillStatus::Closed);
            }
            Ok(())
        }
        RequestSink::SyntheticPending => {
            let mut guard = inner.lock().unwrap_or_else(PoisonError::into_inner);
            guard.completed_synthetic.insert(
                active.request_id,
                SyntheticResponse {
                    status_code,
                    headers,
                    body: Vec::new(),
                },
            );
            drop(guard);
            Ok(())
        }
        RequestSink::LiveStreaming(_) | RequestSink::SyntheticStreaming { .. } => {
            Err(MandrillStatus::Conflict)
        }
    }
}

/// Append RFC 6455 `Upgrade`, `Connection`, and `Sec-WebSocket-Accept` headers when missing.
fn apply_websocket_upgrade_headers(active: &ActiveRequest, headers: &mut Vec<(String, String)>) {
    if !has_header_ci(headers, "upgrade") {
        headers.push(("upgrade".to_owned(), "websocket".to_owned()));
    }
    if !has_header_ci(headers, "connection") {
        headers.push(("connection".to_owned(), "Upgrade".to_owned()));
    }
    if !has_header_ci(headers, "sec-websocket-accept")
        && let Some(key) = active.arena.find_header("sec-websocket-key")
    {
        headers.push((
            "sec-websocket-accept".to_owned(),
            compute_websocket_accept(key.trim()),
        ));
    }
}

/// Apply Layer-1 `After` static headers and [`WebSubsystemState`] security headers.
fn apply_after_headers(
    after_stages: &[PipelineStageEntry],
    web: Option<&WebSubsystemState>,
    active: &ActiveRequest,
    headers: &mut Vec<(String, String)>,
) -> Result<(), MandrillStatus> {
    let mut security_requested = web.is_some_and(WebSubsystemState::is_security_configured);
    for stage in after_stages {
        match stage.stage_name.as_str() {
            "security_headers" => security_requested = true,
            "cache_control"
                if !stage.value.is_empty() && !has_header_ci(headers, "cache-control") =>
            {
                headers.push(("cache-control".to_owned(), stage.value.clone()));
            }
            "compression" | "etag" | "cache_control" => {}
            _ => {
                if !stage.key.is_empty() && !has_header_ci(headers, &stage.key) {
                    headers.push((stage.key.clone(), stage.value.clone()));
                }
            }
        }
    }

    if security_requested && let Some(web_state) = web {
        let origin = active.arena.find_header("origin");
        let sec_headers = web_state.security_response_headers(
            active.nonce.as_ref(),
            origin,
            active.secure_transport,
        )?;
        for (name, val) in sec_headers {
            if name.eq_ignore_ascii_case("vary") {
                append_vary_token(headers, &val);
            } else if !has_header_ci(headers, &name) {
                headers.push((name, val));
            }
        }
    }
    Ok(())
}

/// Owned `(status_code, content_type, headers)` extracted from [`MandrillHttpResponseHead`].
type ExtractedResponseHead = (u16, String, Vec<(String, String)>);

/// Extract and validate status code, `Content-Type`, and caller headers from a C-ABI response head.
///
/// # Safety
/// `head.headers_ptr` and `head.content_type` must be readable for their declared lengths.
unsafe fn extract_response_head(
    head: &MandrillHttpResponseHead,
) -> Result<ExtractedResponseHead, MandrillStatus> {
    let status = StatusCode::from_u16(head.status_code).map_err(|_| MandrillStatus::InvalidArg)?;
    // SAFETY: caller guarantees `content_type` points to readable bytes.
    let ct_bytes =
        unsafe { head.content_type.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
    let content_type = std::str::from_utf8(ct_bytes)
        .map_err(|_| MandrillStatus::InvalidArg)?
        .to_owned();
    if !content_type.is_empty() {
        HeaderValue::from_str(&content_type).map_err(|_| MandrillStatus::ProtocolError)?;
    }

    let count = usize::try_from(head.header_count).map_err(|_| MandrillStatus::InvalidArg)?;
    let mut headers = Vec::with_capacity(count);
    if count > 0 {
        if head.headers_ptr.is_null() {
            return Err(MandrillStatus::InvalidArg);
        }
        // SAFETY: caller guarantees `headers_ptr` points to `count` initialized `MandrillHeaderPair`s.
        let pairs = unsafe { core::slice::from_raw_parts(head.headers_ptr, count) };
        for pair in pairs {
            // SAFETY: caller guarantees each header pair's slices are valid for this call.
            let name_bytes =
                unsafe { pair.name.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
            // SAFETY: caller guarantees each header pair's slices are valid for this call.
            let val_bytes =
                unsafe { pair.value.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
            let name = std::str::from_utf8(name_bytes).map_err(|_| MandrillStatus::InvalidArg)?;
            let value = std::str::from_utf8(val_bytes).map_err(|_| MandrillStatus::InvalidArg)?;
            HeaderName::from_bytes(name.as_bytes()).map_err(|_| MandrillStatus::ProtocolError)?;
            HeaderValue::from_str(value).map_err(|_| MandrillStatus::ProtocolError)?;
            headers.push((name.to_owned(), value.to_owned()));
        }
    }

    Ok((status.as_u16(), content_type, headers))
}

/// Write optional `scheme://host[:port]` prefix into `url` for reverse URL generation.
fn write_authority_prefix(
    url: &mut String,
    auth: &ReverseUrlAuthority<'_>,
) -> Result<(), MandrillStatus> {
    let has_any = auth.scheme.is_some() || auth.host.is_some() || auth.port.is_some();
    if !has_any {
        return Ok(());
    }
    let scheme = auth.scheme.ok_or(MandrillStatus::InvalidArg)?;
    let host = auth.host.ok_or(MandrillStatus::InvalidArg)?;
    if scheme.is_empty()
        || host.is_empty()
        || !scheme
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
        || host
            .bytes()
            .any(|b| b <= 0x20 || b == 0x7F || matches!(b, b'@' | b'/' | b'?' | b'#'))
    {
        return Err(MandrillStatus::InvalidArg);
    }
    url.push_str(scheme);
    url.push_str("://");
    url.push_str(host);
    if let Some(port) = auth.port {
        let is_default = (scheme.eq_ignore_ascii_case("http") && port == 80)
            || (scheme.eq_ignore_ascii_case("https") && port == 443);
        if !is_default {
            let _ = write!(url, ":{port}");
        }
    }
    Ok(())
}

/// Append a little-endian `u32` length prefix followed by raw slice bytes.
fn append_len_prefixed(out: &mut Vec<u8>, bytes: &[u8]) -> Result<(), MandrillStatus> {
    let len = u32::try_from(bytes.len()).map_err(|_| MandrillStatus::InvalidArg)?;
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(bytes);
    Ok(())
}

/// Pack `(name, value)` header pairs into binary `[count:u32_le]([klen:u32_le][k][vlen:u32_le][v])...`.
pub fn pack_header_pairs<'a>(
    headers: impl IntoIterator<Item = (&'a str, &'a str)>,
    count: usize,
) -> Result<Vec<u8>, MandrillStatus> {
    let count_u32 = u32::try_from(count).map_err(|_| MandrillStatus::InvalidArg)?;
    let mut out = Vec::new();
    out.extend_from_slice(&count_u32.to_le_bytes());
    for (k, v) in headers {
        append_len_prefixed(&mut out, k.as_bytes())?;
        append_len_prefixed(&mut out, v.as_bytes())?;
    }
    Ok(out)
}

/// RFC 3986 percent-encode one URL component (`0` = path segment, `1` = query part, `2` = fragment).
pub fn encode_url_part(mode: u32, input: &str) -> Result<String, MandrillStatus> {
    let set = match mode {
        0 => SEGMENT,
        1 => QUERY_PART,
        2 => FRAGMENT,
        _ => return Err(MandrillStatus::InvalidArg),
    };
    Ok(utf8_percent_encode(input, set).to_string())
}

/// Assemble an RFC 3986 URL from validated optional authority (`scheme://host[:port]`),
/// `base_path`, optional percent-encoded query pairs, and optional percent-encoded `#anchor`.
///
/// Preserves existing query strings (joining additional pairs with `'&'`) and inserts query
/// parameters cleanly before any existing `'#'` fragment in `base_path`.
pub fn format_url(
    base_path: &str,
    query: &[(&str, &str)],
    anchor: Option<&str>,
    authority: Option<&ReverseUrlAuthority<'_>>,
) -> Result<String, MandrillStatus> {
    let (before_hash, existing_hash) = match base_path.split_once('#') {
        Some((head, tail)) => (head, Some(tail)),
        None => (base_path, None),
    };
    let mut url = String::new();
    if let Some(auth) = authority {
        write_authority_prefix(&mut url, auth)?;
    }
    url.push_str(before_hash);
    if !query.is_empty() {
        if before_hash.contains('?') {
            if !before_hash.ends_with('?') && !before_hash.ends_with('&') {
                url.push('&');
            }
        } else {
            url.push('?');
        }
        for (idx, (k, v)) in query.iter().enumerate() {
            if idx > 0 {
                url.push('&');
            }
            url.extend(utf8_percent_encode(k, QUERY_PART));
            url.push('=');
            url.extend(utf8_percent_encode(v, QUERY_PART));
        }
    }
    if let Some(frag) = anchor
        && !frag.is_empty()
    {
        url.push('#');
        url.extend(utf8_percent_encode(frag, FRAGMENT));
    } else if let Some(old_frag) = existing_hash {
        url.push('#');
        url.push_str(old_frag);
    }
    Ok(url)
}

/// Split `prefix` on `'/'`, append non-empty `segments`, RFC 3986 percent-encode each segment
/// with [`SEGMENT`], and assemble the full URL via [`format_url`].
pub fn join_encoded_path(
    prefix: &str,
    segments: &[&str],
    query: &[(&str, &str)],
    anchor: Option<&str>,
    authority: Option<&ReverseUrlAuthority<'_>>,
) -> Result<String, MandrillStatus> {
    let mut path = String::new();
    for part in prefix.split('/') {
        if !part.is_empty() {
            path.push('/');
            path.extend(utf8_percent_encode(part, SEGMENT));
        }
    }
    for seg in segments {
        if !seg.is_empty() {
            path.push('/');
            path.extend(utf8_percent_encode(seg, SEGMENT));
        }
    }
    if path.is_empty() {
        path.push('/');
    }
    format_url(&path, query, anchor, authority)
}

/// Resolve and validate an HTTP authority (`"scheme://host[:port]"`) from proxy headers and
/// explicit overrides via `http::uri::Authority`.
///
/// Returns an empty string when no host and no explicit overrides are present, or
/// `Err(MandrillStatus::InvalidArg)` when explicit scheme/port overrides are given without a host
/// or when host/scheme syntax is invalid.
pub fn resolve_authority(
    x_forwarded_host: &str,
    host: &str,
    x_forwarded_proto: &str,
    override_scheme: &str,
    override_host: &str,
    override_port: u16,
) -> Result<String, MandrillStatus> {
    let ov_scheme = override_scheme.trim();
    let ov_host = override_host.trim();
    let ov_port = (override_port != 0).then_some(override_port);
    let xf_host = x_forwarded_host
        .split(',')
        .next()
        .map_or("", str::trim);
    let hdr_host = host.trim();
    let xf_proto = x_forwarded_proto
        .split(',')
        .next()
        .map_or("", str::trim);

    let raw_host_opt = if !ov_host.is_empty() {
        Some(ov_host)
    } else if !xf_host.is_empty() {
        Some(xf_host)
    } else if !hdr_host.is_empty() {
        Some(hdr_host)
    } else {
        None
    };

    let Some(raw_host) = raw_host_opt else {
        if !ov_scheme.is_empty() || ov_port.is_some() {
            return Err(MandrillStatus::InvalidArg);
        }
        return Ok(String::new());
    };

    if raw_host.contains('@') || raw_host.bytes().any(|b| b <= 0x20 || b == 0x7F) {
        return Err(MandrillStatus::InvalidArg);
    }
    let parsed_auth = raw_host
        .parse::<http::uri::Authority>()
        .map_err(|_| MandrillStatus::InvalidArg)?;
    if parsed_auth.as_str().contains('@') || parsed_auth.host().is_empty() {
        return Err(MandrillStatus::InvalidArg);
    }

    let raw_scheme = if !ov_scheme.is_empty() {
        ov_scheme
    } else if !xf_proto.is_empty() {
        xf_proto
    } else {
        "http"
    };
    if !raw_scheme
        .as_bytes()
        .first()
        .is_some_and(u8::is_ascii_alphabetic)
        || !raw_scheme
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
    {
        return Err(MandrillStatus::InvalidArg);
    }
    let scheme = raw_scheme.to_ascii_lowercase();
    let effective_port = ov_port.or_else(|| parsed_auth.port_u16());

    let mut out = String::new();
    let auth = ReverseUrlAuthority {
        scheme: Some(&scheme),
        host: Some(parsed_auth.host()),
        port: effective_port,
    };
    write_authority_prefix(&mut out, &auth)?;
    Ok(out)
}

/// Decode one `application/x-www-form-urlencoded` component (`+` -> space, strict UTF-8 percent-decode).
fn decode_form_component(raw: &str) -> Result<String, MandrillStatus> {
    if raw.contains('+') {
        let replaced = raw.replace('+', " ");
        percent_decode_str(&replaced)
            .decode_utf8()
            .map(std::borrow::Cow::into_owned)
            .map_err(|_| MandrillStatus::InvalidArg)
    } else {
        percent_decode_str(raw)
            .decode_utf8()
            .map(std::borrow::Cow::into_owned)
            .map_err(|_| MandrillStatus::InvalidArg)
    }
}

/// Decode one hex nibble (`0-9`, `a-f`, `A-F`).
const fn decode_hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Strictly percent-decode one RFC 3986 path segment (`+` stays literal, rejects truncated `%`,
/// malformed hex escapes, NUL bytes, and invalid UTF-8).
fn decode_path_segment_strict(raw: &str) -> Result<String, MandrillStatus> {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut idx = 0_usize;
    while let Some(&b) = bytes.get(idx) {
        if b == b'%' {
            let hi = bytes
                .get(idx + 1)
                .copied()
                .and_then(decode_hex_nibble)
                .ok_or(MandrillStatus::InvalidArg)?;
            let lo = bytes
                .get(idx + 2)
                .copied()
                .and_then(decode_hex_nibble)
                .ok_or(MandrillStatus::InvalidArg)?;
            let decoded = (hi << 4) | lo;
            if decoded == 0 {
                return Err(MandrillStatus::InvalidArg);
            }
            out.push(decoded);
            idx += 3;
        } else if b == 0 {
            return Err(MandrillStatus::InvalidArg);
        } else {
            out.push(b);
            idx += 1;
        }
    }
    String::from_utf8(out).map_err(|_| MandrillStatus::InvalidArg)
}

/// Split an RFC 3986 traversal path into strictly percent-decoded UTF-8 segments packed as
/// `[count: u32 LE]([len: u32 LE][utf8 bytes])...`.
pub fn parse_traversal_segments(path: &str) -> Result<Vec<u8>, MandrillStatus> {
    let mut decoded = Vec::new();
    for seg in path.split('/') {
        if !seg.is_empty() {
            decoded.push(decode_path_segment_strict(seg)?);
        }
    }
    let count = u32::try_from(decoded.len()).map_err(|_| MandrillStatus::InvalidArg)?;
    let mut packed = Vec::with_capacity(4 + path.len());
    packed.extend_from_slice(&count.to_le_bytes());
    for seg in &decoded {
        append_len_prefixed(&mut packed, seg.as_bytes())?;
    }
    Ok(packed)
}

/// Look up the first matching parameter value in an RFC 3986 / `application/x-www-form-urlencoded`
/// query or form string (stripping a single leading `'?'` if present), strictly decoding keys and
/// values in Rust.
pub fn find_query_param(raw: &str, target_key: &str) -> Result<Option<String>, MandrillStatus> {
    let query = raw.strip_prefix('?').unwrap_or(raw);
    if query.is_empty() {
        return Ok(None);
    }
    for segment in query.split('&') {
        if segment.is_empty() {
            continue;
        }
        let (raw_k, raw_v) = segment.split_once('=').unwrap_or((segment, ""));
        let decoded_k = decode_form_component(raw_k)?;
        if decoded_k == target_key {
            let decoded_v = decode_form_component(raw_v)?;
            return Ok(Some(decoded_v));
        }
    }
    Ok(None)
}

/// Parse an `application/x-www-form-urlencoded` request body after checking RFC 9110 media type
/// essence (case-insensitive, ignoring `; charset=...`), returning `Ok(None)` when absent or when
/// `content_type` has a different media type.
pub fn find_form_param(
    content_type: &str,
    body_bytes: &[u8],
    key: &str,
) -> Result<Option<String>, MandrillStatus> {
    let essence = trim_http_ws(content_type.split(';').next().unwrap_or(""));
    if !essence.eq_ignore_ascii_case("application/x-www-form-urlencoded") {
        return Ok(None);
    }
    let body_str = core::str::from_utf8(body_bytes).map_err(|_| MandrillStatus::InvalidArg)?;
    find_query_param(body_str, key)
}

/// Parse an RFC 6265 `Set-Cookie` header via `cookie::Cookie::parse` and format `"name=value"`.
pub fn parse_set_cookie_pair(set_cookie_header: &str) -> Result<String, MandrillStatus> {
    let parsed =
        cookie::Cookie::parse(set_cookie_header.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
    if parsed.name().is_empty() {
        return Err(MandrillStatus::InvalidArg);
    }
    Ok(format!("{}={}", parsed.name(), parsed.value()))
}

/// Trim HTTP optional whitespace (`SP`, `HTAB`, `CR`, `LF`).
fn trim_http_ws(s: &str) -> &str {
    s.trim_matches(|ch: char| matches!(ch, ' ' | '\t' | '\r' | '\n'))
}

/// Extract a named RFC 6265 cookie value from a `Cookie` header string (stripping outer quotes).
pub fn find_cookie<'a>(header_val: &'a str, target_name: &str) -> Option<&'a str> {
    for seg in header_val.split(';') {
        let trimmed = trim_http_ws(seg);
        let Some((raw_name, raw_val)) = trimmed.split_once('=') else {
            continue;
        };
        if trim_http_ws(raw_name) == target_name {
            let val = trim_http_ws(raw_val);
            let unquoted = val
                .strip_prefix('"')
                .and_then(|rest| rest.strip_suffix('"'))
                .unwrap_or(val);
            return Some(unquoted);
        }
    }
    None
}

/// Parse an RFC 9110 §12.4.2 quality value (`0..=1`, at most 3 fractional digits) into `0..=1000`.
fn parse_qvalue(raw: &str) -> Option<u16> {
    let s = trim_http_ws(raw).as_bytes();
    match *s {
        [b'1'] => Some(1000),
        [b'1', b'.', ref rest @ ..] if !rest.is_empty() && rest.len() <= 3 => {
            rest.iter().all(|&b| b == b'0').then_some(1000)
        }
        [b'0'] => Some(0),
        [b'0', b'.', ref rest @ ..] if !rest.is_empty() && rest.len() <= 3 => {
            let mut acc = 0_u16;
            let mut scale = 100_u16;
            for &b in rest {
                if !b.is_ascii_digit() {
                    return None;
                }
                acc += u16::from(b - b'0') * scale;
                scale /= 10;
            }
            Some(acc)
        }
        _ => None,
    }
}

/// Parsed RFC 9110 §12.5.1 `Accept` media range.
struct AcceptRange {
    media_type: String,
    media_subtype: String,
    qvalue: u16,
    param_count: u32,
}

/// Parse one comma-separated entry from an `Accept` header.
fn parse_accept_range(entry: &str) -> Option<AcceptRange> {
    let clean = trim_http_ws(entry);
    if clean.is_empty() {
        return None;
    }
    let mut parts = clean.split(';');
    let range_raw = trim_http_ws(parts.next()?);
    if range_raw.bytes().any(|b| matches!(b, b' ' | b'\t' | b'\r' | b'\n')) {
        return None;
    }
    let (raw_t, raw_s) = range_raw.split_once('/')?;
    if raw_s.contains('/') || raw_t.is_empty() || raw_s.is_empty() {
        return None;
    }
    let media_type = raw_t.to_ascii_lowercase();
    let media_subtype = raw_s.to_ascii_lowercase();
    if media_type == "*" && media_subtype != "*" {
        return None;
    }
    let mut qvalue = 1000_u16;
    let mut param_count = 0_u32;
    for raw_param in parts {
        let p = trim_http_ws(raw_param);
        if p.is_empty() {
            continue;
        }
        let (pk, pv) = p.split_once('=')?;
        let key = trim_http_ws(pk);
        let val = trim_http_ws(pv);
        if key.eq_ignore_ascii_case("q") {
            qvalue = parse_qvalue(val)?;
        } else {
            param_count = param_count.saturating_add(1);
        }
    }
    Some(AcceptRange {
        media_type,
        media_subtype,
        qvalue,
        param_count,
    })
}

/// Negotiate the winning offered `(media_type, media_subtype)` index per RFC 9110 §12.5.1.
pub fn negotiate_accept(accept_header: &str, offered: &[(&str, &str)]) -> Option<usize> {
    if offered.is_empty() {
        return None;
    }
    let trimmed = trim_http_ws(accept_header);
    if trimmed.is_empty() {
        return Some(0);
    }
    let ranges: Vec<AcceptRange> = trimmed.split(',').filter_map(parse_accept_range).collect();
    let mut best: Option<(usize, u16, u8, u32)> = None;
    for (idx, (raw_t, raw_s)) in offered.iter().enumerate() {
        let off_t = raw_t.to_ascii_lowercase();
        let off_s = raw_s.to_ascii_lowercase();
        let mut matched: Option<(u8, u32, u16)> = None;
        for range in &ranges {
            let spec = if range.media_type == off_t && range.media_subtype == off_s {
                3_u8
            } else if range.media_type == off_t && range.media_subtype == "*" {
                2_u8
            } else {
                u8::from(range.media_type == "*" && range.media_subtype == "*")
            };
            if spec > 0 {
                let candidate = (spec, range.param_count, range.qvalue);
                if matched.is_none_or(|cur| candidate > cur) {
                    matched = Some(candidate);
                }
            }
        }
        if let Some((spec, params, q)) = matched
            && q > 0
        {
            let rank = (q, spec, params);
            if best.is_none_or(|(_, bq, bs, bp)| rank > (bq, bs, bp)) {
                best = Some((idx, q, spec, params));
            }
        }
    }
    best.map(|(idx, _, _, _)| idx)
}

/// Parse `media_type_str` (e.g., `"text/html; charset=utf-8"`) and test whether it is acceptable
/// under RFC 9110 §12.5.1 `accept_header` via [`negotiate_accept`].
pub fn accept_matches(accept_header: &str, media_type_str: &str) -> Result<bool, MandrillStatus> {
    let essence = trim_http_ws(media_type_str.split(';').next().unwrap_or(""));
    if essence.is_empty()
        || essence
            .bytes()
            .any(|b| matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
    {
        return Err(MandrillStatus::InvalidArg);
    }
    let Some((raw_t, raw_s)) = essence.split_once('/') else {
        return Err(MandrillStatus::InvalidArg);
    };
    if raw_t.is_empty() || raw_s.is_empty() || raw_s.contains('/') {
        return Err(MandrillStatus::InvalidArg);
    }
    Ok(negotiate_accept(accept_header, &[(raw_t, raw_s)]).is_some())
}

/// Append RFC 3986 percent-encoded route path segments to `url`.
fn write_route_path(
    url: &mut String,
    route: &CompiledRoute,
    params: &[(&str, &str)],
) -> Result<(), MandrillStatus> {
    if route.segments.is_empty() {
        url.push('/');
        return Ok(());
    }
    for segment in &route.segments {
        match segment {
            RouteSegment::Literal(lit) => {
                url.push('/');
                url.push_str(lit);
            }
            RouteSegment::Capture(name) => {
                let value = params
                    .iter()
                    .find(|(k, _)| *k == name)
                    .map(|(_, v)| *v)
                    .ok_or(MandrillStatus::InvalidArg)?;
                if value.is_empty() {
                    return Err(MandrillStatus::InvalidArg);
                }
                url.push('/');
                url.extend(utf8_percent_encode(value, SEGMENT));
            }
            RouteSegment::Wildcard(name) => {
                if let Some((_, tail)) = params.iter().find(|(k, _)| *k == name) {
                    let trimmed = tail.trim_start_matches('/');
                    if !trimmed.is_empty() {
                        url.push('/');
                        for (idx, part) in trimmed.split('/').enumerate() {
                            if idx > 0 {
                                url.push('/');
                            }
                            url.extend(utf8_percent_encode(part, SEGMENT));
                        }
                    }
                }
            }
        }
    }
    Ok(())
}

/// Build an inbound [`MandrillEvent`] (`HttpRequest` or `WsConnect`).
#[must_use]
fn build_inbound_event(
    req_id: u64,
    route_id: u32,
    is_websocket: bool,
    trace_id_hi: u64,
    trace_id_lo: u64,
) -> MandrillEvent {
    let kind = if is_websocket {
        MandrillEventKind::WsConnect as u32
    } else {
        MandrillEventKind::HttpRequest as u32
    };
    MandrillEvent {
        kind,
        status: MandrillStatus::Ok.as_i32(),
        op_id: 0,
        resource_id: req_id,
        aux_id: u64::from(route_id),
        flags: 0,
        payload_len: 0,
        payload_ptr: core::ptr::null(),
        trace_id_hi,
        trace_id_lo,
    }
}

/// Synchronously enqueue `event` onto [`EventRing`] without spawning a background task.
fn push_event_sync_now(env: &MandrillRuntimeEnv, event: MandrillEvent) -> MandrillStatus {
    let queue = match env.event_ring.try_clone_queue() {
        Ok(q) => q,
        Err(err) => return map_memory_error(err),
    };
    let offer = match queue.offer_native(move || event) {
        Ok(pending) => pending,
        Err((err, _)) => return map_memory_error(err),
    };
    let mut cx = Context::from_waker(Waker::noop());
    match pin!(offer).poll(&mut cx) {
        Poll::Ready(Exit::Success(())) => MandrillStatus::Ok,
        Poll::Ready(Exit::Fail(QueueError::Shutdown)) => MandrillStatus::Closed,
        Poll::Ready(Exit::Interrupted) => MandrillStatus::Cancelled,
        Poll::Ready(Exit::Die(_) | Exit::FinalizationFailed(_)) => MandrillStatus::InternalDefect,
        Poll::Pending => MandrillStatus::NoSlot,
    }
}

/// Check registered Layer-1 `Preconditions` stages for an immediate `304 Not Modified` short-circuit.
fn check_preconditions_short_circuit(
    precondition_stages: &[PipelineStageEntry],
    inbound: &ParsedInboundRequest,
) -> Option<PreparedHttpResponse> {
    if !matches!(inbound.method, Method::GET | Method::HEAD) {
        return None;
    }
    let inm = find_header_ci(&inbound.headers, "if-none-match")?;
    for stage in precondition_stages {
        if stage.stage_name == "etag_preconditions"
            && !stage.value.is_empty()
            && (stage.key.is_empty() || inbound.path == stage.key)
            && if_none_match_matches(inm, &stage.value)
        {
            return Some(PreparedHttpResponse {
                status_code: StatusCode::NOT_MODIFIED.as_u16(),
                headers: vec![("etag".to_owned(), stage.value.clone())],
                body: Vec::new(),
                suppress_body: true,
            });
        }
    }
    None
}

/// Negotiate the request-pinned locale tag when [`WebSubsystemState`] has an active catalog.
fn resolve_request_locale(
    web: Option<&WebSubsystemState>,
    headers: &[(String, String)],
    matched: Option<&(u32, Vec<(String, String)>)>,
) -> String {
    let Some(web_state) = web else {
        return String::new();
    };
    let accept_lang = find_header_ci(headers, "accept-language");
    let explicit_locale = matched.and_then(|(_, caps)| {
        caps.iter()
            .find(|(k, _)| k == "lang" || k == "locale")
            .map(|(_, v)| v.as_str())
    });
    web_state
        .pin_request_locale(accept_lang, explicit_locale)
        .map_or_else(|_| String::new(), |(_, tag)| tag)
}

/// Run Layer-1 `Before` and `Preconditions` stages (body limit, route matching, `CSP` nonce,
/// locale pinning, `traceparent`, `If-None-Match` -> `304`).
fn run_layer1_inbound(
    inner: &Mutex<HttpServerInner>,
    web: Option<&WebSubsystemState>,
    inbound: &mut ParsedInboundRequest,
) -> Result<Layer1Decision, MandrillStatus> {
    let (before_stages, precondition_stages, matched) = {
        let guard = inner.lock().unwrap_or_else(PoisonError::into_inner);
        if guard.closed {
            return Err(MandrillStatus::Closed);
        }
        let matched = match_registered_route(
            &guard.routes,
            &inbound.method,
            &inbound.path,
            inbound.is_websocket,
        );
        (
            guard.pipeline_before.clone(),
            guard.pipeline_preconditions.clone(),
            matched,
        )
    };

    let mut effective_body_limit = web.and_then(WebSubsystemState::max_body_bytes);
    let mut nonce_requested = web.is_some_and(WebSubsystemState::csp_nonce_enabled);
    let mut locale_requested = web.is_some();

    for stage in &before_stages {
        match stage.stage_name.as_str() {
            "csp_nonce" => nonce_requested = true,
            "locale_extract" => locale_requested = true,
            "body_limit" => {
                if let Ok(limit) = stage.value.trim().parse::<u64>() {
                    effective_body_limit =
                        Some(effective_body_limit.map_or(limit, |prev| prev.min(limit)));
                }
            }
            _ => {
                if !stage.key.is_empty() && !has_header_ci(&inbound.headers, &stage.key) {
                    inbound
                        .headers
                        .push((stage.key.clone(), stage.value.clone()));
                }
            }
        }
    }

    if let Some(limit) = effective_body_limit
        && u64::try_from(inbound.body.len()).unwrap_or(u64::MAX) > limit
    {
        return Ok(Layer1Decision::ShortCircuit(PreparedHttpResponse {
            status_code: StatusCode::PAYLOAD_TOO_LARGE.as_u16(),
            headers: vec![("content-type".to_owned(), "text/plain; charset=utf-8".to_owned())],
            body: b"Payload Too Large".to_vec(),
            suppress_body: inbound.method == Method::HEAD,
        }));
    }

    if let Some(short) = check_preconditions_short_circuit(&precondition_stages, inbound) {
        return Ok(Layer1Decision::ShortCircuit(short));
    }

    let nonce = if nonce_requested {
        web.map(WebSubsystemState::generate_csp_nonce).transpose()?
    } else {
        None
    };
    let locale_tag = if locale_requested {
        resolve_request_locale(web, &inbound.headers, matched.as_ref())
    } else {
        String::new()
    };
    let (trace_id_hi, trace_id_lo) = find_header_ci(&inbound.headers, "traceparent")
        .and_then(parse_w3c_traceparent)
        .unwrap_or((0, 0));
    let (route_id, captures) = matched.unwrap_or((0, Vec::new()));

    Ok(Layer1Decision::Admit {
        route_id,
        trace_id_hi,
        trace_id_lo,
        nonce,
        locale_tag,
        captures,
    })
}

/// Match an inbound request against registered routes in declaration order.
#[must_use]
fn match_registered_route(
    routes: &[CompiledRoute],
    method: &Method,
    path: &str,
    is_websocket: bool,
) -> Option<(u32, Vec<(String, String)>)> {
    for route in routes {
        if route.is_websocket() != is_websocket {
            continue;
        }
        let method_ok = route.method.as_ref().is_none_or(|m| m == method);
        if method_ok && let Some(captures) = match_route_segments(route, path) {
            return Some((route.route_id, captures));
        }
    }
    if *method == Method::HEAD && !is_websocket {
        for route in routes {
            if !route.is_websocket()
                && route.method.as_ref() == Some(&Method::GET)
                && let Some(captures) = match_route_segments(route, path)
            {
                return Some((route.route_id, captures));
            }
        }
    }
    None
}

/// Accept loop running purely on Tokio (zero SBCL callbacks).
async fn run_accept_loop(
    listener: TcpListener,
    memory: Memory<'static>,
    ctx: Arc<ConnectionContext>,
    mut shutdown_rx: watch::Receiver<bool>,
) {
    loop {
        if *shutdown_rx.borrow() {
            break;
        }
        let accepted = {
            let accept_fut = pin!(listener.accept());
            let stop_fut = pin!(shutdown_rx.changed());
            match select(accept_fut, stop_fut).await {
                Either::Left((res, _)) => res,
                Either::Right((_, _)) => break,
            }
        };
        let Ok((stream, _peer)) = accepted else {
            continue;
        };
        let Ok(mem_clone) = memory.try_clone() else {
            drop(stream);
            continue;
        };
        let Ok(permit) = ctx.env.task_admission.admit() else {
            drop(stream);
            continue;
        };
        let ctx_clone = Arc::clone(&ctx);
        let conn_shutdown = shutdown_rx.clone();
        drop(tokio::spawn(async move {
            handle_tcp_connection(stream, mem_clone, ctx_clone, conn_shutdown).await;
            drop(permit);
        }));
    }
}

/// Compute the maximum inbound HTTP request size bounded by caller policy and [`REGION_SERVER`].
#[must_use]
fn effective_inbound_bound(memory: &Memory<'static>, web: Option<&WebSubsystemState>) -> usize {
    let region_avail = memory.usage(REGION_SERVER).map_or(0, |u| {
        u.committed.get().saturating_sub(u.active_backing.get())
    });
    web.and_then(WebSubsystemState::max_body_bytes)
        .and_then(|limit| usize::try_from(limit).ok())
        .map_or(region_avail, |limit| limit.min(region_avail))
}

/// Handle a single accepted TCP `HTTP/1.1` connection purely on Tokio (zero SBCL callbacks).
async fn handle_tcp_connection(
    mut stream: TcpStream,
    memory: Memory<'static>,
    ctx: Arc<ConnectionContext>,
    mut shutdown_rx: watch::Receiver<bool>,
) {
    if *shutdown_rx.borrow() {
        return;
    }
    let max_bytes = effective_inbound_bound(&memory, ctx.web.as_deref());
    let read_outcome = {
        let req_fut = pin!(read_http1_request(&mut stream, max_bytes));
        let stop_fut = pin!(shutdown_rx.changed());
        match select(req_fut, stop_fut).await {
            Either::Left((res, _)) => res,
            Either::Right((_, _)) => return,
        }
    };
    let (mut inbound, leftover) = match read_outcome {
        Ok(Some(req_and_tail)) => req_and_tail,
        Ok(None) => return,
        Err(status_code) => {
            let _ = write_simple_error_response(&mut stream, status_code).await;
            return;
        }
    };

    if let Some(web_state) = &ctx.web {
        web_state.record_http_request_started();
    }

    let Ok(decision) = run_layer1_inbound(&ctx.inner, ctx.web.as_deref(), &mut inbound) else {
        run_on_exit_stages(&ctx.inner, ctx.web.as_deref(), &ctx.on_exit_executions);
        let _ = write_simple_error_response(&mut stream, StatusCode::INTERNAL_SERVER_ERROR).await;
        return;
    };

    match decision {
        Layer1Decision::ShortCircuit(resp) => {
            run_on_exit_stages(&ctx.inner, ctx.web.as_deref(), &ctx.on_exit_executions);
            let _ = write_finite_http1_response(&mut stream, &resp).await;
        }
        Layer1Decision::Admit {
            route_id,
            trace_id_hi,
            trace_id_lo,
            nonce,
            locale_tag,
            captures,
        } => {
            dispatch_admitted_tcp_request(
                &mut stream,
                &memory,
                &ctx,
                &inbound,
                AdmittedMeta {
                    route_id,
                    trace_id_hi,
                    trace_id_lo,
                    nonce,
                    locale_tag,
                    captures,
                },
                &leftover,
                &mut shutdown_rx,
            )
            .await;
        }
    }
}

/// Admit a live TCP request into [`REGION_SERVER`], notify [`EventRing`], and await its reply.
async fn dispatch_admitted_tcp_request(
    stream: &mut TcpStream,
    memory: &Memory<'static>,
    ctx: &ConnectionContext,
    inbound: &ParsedInboundRequest,
    meta: AdmittedMeta,
    leftover: &[u8],
    shutdown_rx: &mut watch::Receiver<bool>,
) {
    let (reply_tx, reply_rx) = oneshot::channel();
    let route_id = meta.route_id;
    let trace_id_hi = meta.trace_id_hi;
    let trace_id_lo = meta.trace_id_lo;

    let req_id = match register_live_request(memory, &ctx.inner, inbound, meta, reply_tx) {
        Ok(id) => id,
        Err(status) => {
            run_on_exit_stages(&ctx.inner, ctx.web.as_deref(), &ctx.on_exit_executions);
            let code = if status == MandrillStatus::MemoryUnderbudget {
                StatusCode::SERVICE_UNAVAILABLE
            } else {
                StatusCode::INTERNAL_SERVER_ERROR
            };
            let _ = write_simple_error_response(stream, code).await;
            return;
        }
    };

    let Ok(queue) = ctx.env.event_ring.try_clone_queue() else {
        cleanup_abandoned_live_request(ctx, req_id);
        let _ = write_simple_error_response(stream, StatusCode::SERVICE_UNAVAILABLE).await;
        return;
    };
    let event = build_inbound_event(req_id, route_id, inbound.is_websocket, trace_id_hi, trace_id_lo);
    if EventRing::push_async(queue, event).await != MandrillStatus::Ok {
        cleanup_abandoned_live_request(ctx, req_id);
        let _ = write_simple_error_response(stream, StatusCode::SERVICE_UNAVAILABLE).await;
        return;
    }

    let max_frame_bytes = effective_inbound_bound(memory, ctx.web.as_deref());
    await_and_deliver_live_reply(
        stream,
        ctx,
        LiveReplyTarget {
            req_id,
            is_websocket: inbound.is_websocket,
            max_frame_bytes,
        },
        leftover,
        reply_rx,
        shutdown_rx,
    )
    .await;
}

/// Pack a live inbound HTTP request into [`REGION_SERVER`] and register it in `active_requests`.
fn register_live_request(
    memory: &Memory<'static>,
    inner: &Mutex<HttpServerInner>,
    inbound: &ParsedInboundRequest,
    meta: AdmittedMeta,
    reply_tx: oneshot::Sender<LiveReply>,
) -> Result<u64, MandrillStatus> {
    let nonce_str = meta.nonce.as_ref().map_or("", ResponseNonce::as_str);
    let arena = RequestArena::pack(
        memory,
        &ArenaInputs {
            method: inbound.method.as_str(),
            path: &inbound.path,
            query: &inbound.query,
            csp_nonce: nonce_str,
            locale_tag: &meta.locale_tag,
            headers: &inbound.headers,
            captures: &meta.captures,
            body: &inbound.body,
        },
    )?;

    let mut guard = inner.lock().unwrap_or_else(PoisonError::into_inner);
    if guard.closed {
        return Err(MandrillStatus::Closed);
    }
    let req_id = guard.next_request_id;
    guard.next_request_id = guard
        .next_request_id
        .checked_add(1)
        .ok_or(MandrillStatus::InternalDefect)?;
    guard.active_requests.insert(
        req_id,
        ActiveRequest {
            request_id: req_id,
            route_id: meta.route_id,
            is_websocket: inbound.is_websocket,
            secure_transport: inbound.secure_transport,
            trace_id_hi: meta.trace_id_hi,
            trace_id_lo: meta.trace_id_lo,
            nonce: meta.nonce,
            arena,
            sink: RequestSink::LivePending(reply_tx),
        },
    );
    drop(guard);
    Ok(req_id)
}

/// Remove an abandoned live request and release its [`REGION_SERVER`] arena.
fn cleanup_abandoned_live_request(ctx: &ConnectionContext, req_id: u64) {
    let removed = {
        let mut guard = ctx.inner.lock().unwrap_or_else(PoisonError::into_inner);
        guard.active_requests.remove(&req_id).is_some()
    };
    if removed {
        run_on_exit_stages(&ctx.inner, ctx.web.as_deref(), &ctx.on_exit_executions);
    }
}

/// Push [`MandrillEventKind::HttpClientDisconnect`] onto [`EventRing`] for cooperative cancellation.
async fn notify_client_disconnect(env: &MandrillRuntimeEnv, req_id: u64) {
    let Ok(queue) = env.event_ring.try_clone_queue() else {
        return;
    };
    let event = MandrillEvent {
        kind: MandrillEventKind::HttpClientDisconnect as u32,
        status: MandrillStatus::Cancelled.as_i32(),
        op_id: 0,
        resource_id: req_id,
        aux_id: 0,
        flags: 0,
        payload_len: 0,
        payload_ptr: core::ptr::null(),
        trace_id_hi: 0,
        trace_id_lo: 0,
    };
    let _ = EventRing::push_async(queue, event).await;
}

/// Wait non-destructively until TCP EOF or socket error indicates client disconnect.
async fn wait_for_client_disconnect(stream: &TcpStream) {
    let mut probe = [0_u8; 1];
    match stream.peek(&mut probe).await {
        Ok(0) | Err(_) => {}
        Ok(_) => core::future::pending::<()>().await,
    }
}

/// Connection parameters passed into [`await_and_deliver_live_reply`].
#[derive(Clone, Copy)]
struct LiveReplyTarget {
    req_id: u64,
    is_websocket: bool,
    max_frame_bytes: usize,
}

/// Await a response from SBCL (racing shutdown and client disconnect) and write it to `stream`.
async fn await_and_deliver_live_reply(
    stream: &mut TcpStream,
    ctx: &ConnectionContext,
    target: LiveReplyTarget,
    leftover: &[u8],
    reply_rx: oneshot::Receiver<LiveReply>,
    shutdown_rx: &mut watch::Receiver<bool>,
) {
    let req_id = target.req_id;
    if *shutdown_rx.borrow() {
        cleanup_abandoned_live_request(ctx, req_id);
        return;
    }
    let reply = {
        let r_fut = pin!(reply_rx);
        let s_fut = pin!(shutdown_rx.changed());
        if target.is_websocket {
            match select(r_fut, s_fut).await {
                Either::Left((Ok(r), _)) => r,
                Either::Left((Err(_), _)) | Either::Right((_, _)) => {
                    cleanup_abandoned_live_request(ctx, req_id);
                    return;
                }
            }
        } else {
            let d_fut = pin!(wait_for_client_disconnect(stream));
            let abort_fut = pin!(select(s_fut, d_fut));
            match select(r_fut, abort_fut).await {
                Either::Left((Ok(r), _)) => r,
                Either::Left((Err(_), _)) | Either::Right((Either::Left(_), _)) => {
                    cleanup_abandoned_live_request(ctx, req_id);
                    return;
                }
                Either::Right((Either::Right(_), _)) => {
                    cleanup_abandoned_live_request(ctx, req_id);
                    notify_client_disconnect(&ctx.env, req_id).await;
                    return;
                }
            }
        }
    };

    match reply {
        LiveReply::Finite(resp) => {
            let _ = write_finite_http1_response(stream, &resp).await;
        }
        LiveReply::WebSocketUpgrade {
            status_code,
            headers,
            rx,
        } => {
            if write_http1_head_only(stream, status_code, &headers, false)
                .await
                .is_err()
            {
                finish_websocket_session(ctx, req_id).await;
                return;
            }
            run_websocket_session(
                stream,
                ctx,
                req_id,
                rx,
                shutdown_rx,
                target.max_frame_bytes,
                leftover,
            )
            .await;
        }
        LiveReply::Stream {
            status_code,
            headers,
            mut rx,
        } => {
            if write_http1_head_only(stream, status_code, &headers, true)
                .await
                .is_err()
            {
                cleanup_abandoned_live_request(ctx, req_id);
                notify_client_disconnect(&ctx.env, req_id).await;
                return;
            }
            while let Some(msg) = rx.recv().await {
                match msg {
                    StreamMessage::Chunk(chunk) => {
                        if write_chunked_frame(stream, &chunk).await.is_err() {
                            cleanup_abandoned_live_request(ctx, req_id);
                            notify_client_disconnect(&ctx.env, req_id).await;
                            return;
                        }
                    }
                    StreamMessage::Finish => {
                        let _ = stream.write_all(b"0\r\n\r\n").await;
                        let _ = stream.flush().await;
                        break;
                    }
                }
            }
        }
    }
}

/// Validate RFC 6455 §7.4.1 wire-permitted `WebSocket` close status codes.
#[must_use]
const fn is_valid_ws_close_code(code: u16) -> bool {
    matches!(code, 1000..=1003 | 1007..=1014 | 3000..=4999)
}

/// Decoded single RFC 6455 frame extracted from the connection read buffer.
struct ParsedWsFrame {
    fin: bool,
    opcode: u8,
    payload: Vec<u8>,
    consumed: usize,
}

/// Result of attempting to parse one complete RFC 6455 frame from buffered bytes.
enum WsParseStep {
    Incomplete,
    Frame(ParsedWsFrame),
}

/// RFC 6455 framing violation mapped directly to wire Close status codes.
enum WsFrameError {
    ProtocolError,
    MessageTooBig,
}

/// Continuation reassembly state across fragmented RFC 6455 data messages.
struct WsFragmentState {
    opcode: Option<u8>,
    buffer: Vec<u8>,
}

/// Action returned after handling one inbound RFC 6455 frame.
enum WsLoopAction {
    Continue,
    Close,
}

/// Parse one masked client-to-server RFC 6455 frame from `buf` without advancing it.
fn try_parse_ws_frame(buf: &[u8], max_frame_bytes: usize) -> Result<WsParseStep, WsFrameError> {
    let (Some(&b0), Some(&b1)) = (buf.first(), buf.get(1)) else {
        return Ok(WsParseStep::Incomplete);
    };
    if (b0 & WS_RSV_MASK) != 0 || (b1 & WS_MASK_BIT) == 0 {
        return Err(WsFrameError::ProtocolError);
    }
    let fin = (b0 & WS_FIN_BIT) != 0;
    let opcode = b0 & WS_OPCODE_MASK;
    let len7 = b1 & WS_LEN_MASK;

    let (payload_len, mut offset) = match len7 {
        0..=125 => (usize::from(len7), 2_usize),
        WS_LEN_EXT16 => {
            let Some(ext) = buf.get(2..4) else {
                return Ok(WsParseStep::Incomplete);
            };
            let arr: [u8; 2] = ext.try_into().map_err(|_| WsFrameError::ProtocolError)?;
            (usize::from(u16::from_be_bytes(arr)), 4_usize)
        }
        WS_LEN_EXT64 => {
            let Some(ext) = buf.get(2..10) else {
                return Ok(WsParseStep::Incomplete);
            };
            let arr: [u8; 8] = ext.try_into().map_err(|_| WsFrameError::ProtocolError)?;
            let raw_len = u64::from_be_bytes(arr);
            if (raw_len & (1_u64 << 63)) != 0 {
                return Err(WsFrameError::ProtocolError);
            }
            let parsed = usize::try_from(raw_len).map_err(|_| WsFrameError::MessageTooBig)?;
            (parsed, 10_usize)
        }
        _ => return Err(WsFrameError::ProtocolError),
    };

    let is_control = (opcode & 0x08) != 0;
    if is_control && (!fin || payload_len > WS_MAX_CONTROL_PAYLOAD) {
        return Err(WsFrameError::ProtocolError);
    }
    if (max_frame_bytes > 0 && payload_len > max_frame_bytes) || u32::try_from(payload_len).is_err()
    {
        return Err(WsFrameError::MessageTooBig);
    }

    let mask_end = offset
        .checked_add(WS_MASK_KEY_BYTES)
        .ok_or(WsFrameError::MessageTooBig)?;
    let total_len = mask_end
        .checked_add(payload_len)
        .ok_or(WsFrameError::MessageTooBig)?;
    if buf.len() < total_len {
        return Ok(WsParseStep::Incomplete);
    }

    let mask_slice = buf
        .get(offset..mask_end)
        .ok_or(WsFrameError::ProtocolError)?;
    let mask_key: [u8; WS_MASK_KEY_BYTES] = mask_slice
        .try_into()
        .map_err(|_| WsFrameError::ProtocolError)?;
    offset = mask_end;
    let raw_payload = buf
        .get(offset..total_len)
        .ok_or(WsFrameError::ProtocolError)?;

    // RFC 6455 §5.3 unmasking: transformed-octet-i = original-octet-i XOR masking-key[i mod 4].
    let mut payload = Vec::with_capacity(payload_len);
    for (idx, &byte) in raw_payload.iter().enumerate() {
        let key_byte = mask_key.get(idx % WS_MASK_KEY_BYTES).copied().unwrap_or(0);
        payload.push(byte ^ key_byte);
    }

    Ok(WsParseStep::Frame(ParsedWsFrame {
        fin,
        opcode,
        payload,
        consumed: total_len,
    }))
}

/// Write one unmasked server-to-client RFC 6455 frame and flush immediately.
async fn write_ws_frame(
    writer: &mut tokio::net::tcp::WriteHalf<'_>,
    opcode: u8,
    payload: &[u8],
) -> std::io::Result<()> {
    let mut header = [0_u8; 10];
    let head_len = if let Some(b0) = header.first_mut() {
        *b0 = WS_FIN_BIT | (opcode & WS_OPCODE_MASK);
        if payload.len() <= WS_MAX_CONTROL_PAYLOAD {
            if let Some(b1) = header.get_mut(1) {
                *b1 = u8::try_from(payload.len()).unwrap_or(0);
            }
            2_usize
        } else if let Ok(len16) = u16::try_from(payload.len()) {
            if let Some(b1) = header.get_mut(1) {
                *b1 = WS_LEN_EXT16;
            }
            if let Some(dst) = header.get_mut(2..4) {
                dst.copy_from_slice(&len16.to_be_bytes());
            }
            4_usize
        } else {
            let len64 = u64::try_from(payload.len()).map_err(|_| {
                std::io::Error::new(std::io::ErrorKind::InvalidInput, "frame length overflow")
            })?;
            if let Some(b1) = header.get_mut(1) {
                *b1 = WS_LEN_EXT64;
            }
            if let Some(dst) = header.get_mut(2..10) {
                dst.copy_from_slice(&len64.to_be_bytes());
            }
            10_usize
        }
    } else {
        0_usize
    };
    if let Some(head_slice) = header.get(..head_len) {
        writer.write_all(head_slice).await?;
    }
    if !payload.is_empty() {
        writer.write_all(payload).await?;
    }
    writer.flush().await
}

/// Write an unmasked RFC 6455 Close control frame (`0x88` + big-endian `code` + UTF-8 `reason`).
async fn write_ws_close_frame(
    writer: &mut tokio::net::tcp::WriteHalf<'_>,
    code: u16,
    reason: &str,
) -> std::io::Result<()> {
    let mut payload = Vec::with_capacity(WS_CLOSE_CODE_BYTES + reason.len());
    payload.extend_from_slice(&code.to_be_bytes());
    payload.extend_from_slice(reason.as_bytes());
    write_ws_frame(writer, WS_OPCODE_CLOSE, &payload).await
}

/// Pin an assembled RFC 6455 Text/Binary message in [`EventPayloadStore`] and push onto [`EventRing`].
async fn deliver_ws_data_message(
    ctx: &ConnectionContext,
    writer: &mut tokio::net::tcp::WriteHalf<'_>,
    req_id: u64,
    opcode: u8,
    bytes: Vec<u8>,
) -> WsLoopAction {
    let kind = match opcode {
        WS_OPCODE_TEXT => {
            if core::str::from_utf8(&bytes).is_err() {
                let _ = write_ws_close_frame(writer, WS_CLOSE_INVALID_PAYLOAD, "Invalid UTF-8").await;
                return WsLoopAction::Close;
            }
            MandrillEventKind::WsMessageText as u32
        }
        WS_OPCODE_BINARY => MandrillEventKind::WsMessageBytes as u32,
        _ => {
            let _ = write_ws_close_frame(writer, WS_CLOSE_PROTOCOL_ERROR, "Unknown opcode").await;
            return WsLoopAction::Close;
        }
    };

    let Ok(queue) = ctx.env.event_ring.try_clone_queue() else {
        return WsLoopAction::Close;
    };
    let (payload_id, ptr, len) = ctx.event_payloads.insert(bytes);
    let event = MandrillEvent {
        kind,
        status: MandrillStatus::Ok.as_i32(),
        op_id: 0,
        resource_id: req_id,
        aux_id: payload_id,
        flags: 0,
        payload_len: len,
        payload_ptr: ptr,
        trace_id_hi: 0,
        trace_id_lo: 0,
    };
    if EventRing::push_async(queue, event).await != MandrillStatus::Ok {
        let _ = ctx.event_payloads.release(payload_id);
        return WsLoopAction::Close;
    }
    WsLoopAction::Continue
}

/// Handle one decoded inbound RFC 6455 frame (control, single-frame data, or continuation).
async fn handle_ws_frame(
    ctx: &ConnectionContext,
    writer: &mut tokio::net::tcp::WriteHalf<'_>,
    req_id: u64,
    max_frame_bytes: usize,
    frag: &mut WsFragmentState,
    frame: ParsedWsFrame,
) -> WsLoopAction {
    match frame.opcode {
        WS_OPCODE_PING => {
            if write_ws_frame(writer, WS_OPCODE_PONG, &frame.payload)
                .await
                .is_err()
            {
                return WsLoopAction::Close;
            }
            WsLoopAction::Continue
        }
        WS_OPCODE_PONG => WsLoopAction::Continue,
        WS_OPCODE_CLOSE => {
            if frame.payload.len() == 1 {
                let _ = write_ws_close_frame(writer, WS_CLOSE_PROTOCOL_ERROR, "Invalid close").await;
            } else if frame.payload.len() >= WS_CLOSE_CODE_BYTES {
                let code = frame
                    .payload
                    .get(..WS_CLOSE_CODE_BYTES)
                    .and_then(|s| <[u8; 2]>::try_from(s).ok())
                    .map_or(0, u16::from_be_bytes);
                let reason = frame.payload.get(WS_CLOSE_CODE_BYTES..).unwrap_or(&[]);
                if core::str::from_utf8(reason).is_err() {
                    let _ =
                        write_ws_close_frame(writer, WS_CLOSE_INVALID_PAYLOAD, "Invalid UTF-8")
                            .await;
                } else if !is_valid_ws_close_code(code) {
                    let _ =
                        write_ws_close_frame(writer, WS_CLOSE_PROTOCOL_ERROR, "Invalid close code")
                            .await;
                } else {
                    let _ = write_ws_frame(writer, WS_OPCODE_CLOSE, &frame.payload).await;
                }
            } else {
                let _ = write_ws_frame(writer, WS_OPCODE_CLOSE, &[]).await;
            }
            WsLoopAction::Close
        }
        WS_OPCODE_TEXT | WS_OPCODE_BINARY => {
            if frag.opcode.is_some() {
                let _ = write_ws_close_frame(writer, WS_CLOSE_PROTOCOL_ERROR, "Expected continuation")
                    .await;
                return WsLoopAction::Close;
            }
            if frame.fin {
                deliver_ws_data_message(ctx, writer, req_id, frame.opcode, frame.payload).await
            } else {
                frag.opcode = Some(frame.opcode);
                frag.buffer = frame.payload;
                WsLoopAction::Continue
            }
        }
        WS_OPCODE_CONTINUATION => {
            let Some(active_opcode) = frag.opcode else {
                let _ = write_ws_close_frame(
                    writer,
                    WS_CLOSE_PROTOCOL_ERROR,
                    "Unexpected continuation",
                )
                .await;
                return WsLoopAction::Close;
            };
            let Some(next_total) = frag.buffer.len().checked_add(frame.payload.len()) else {
                let _ = write_ws_close_frame(writer, WS_CLOSE_MESSAGE_TOO_BIG, "Message too big")
                    .await;
                return WsLoopAction::Close;
            };
            if (max_frame_bytes > 0 && next_total > max_frame_bytes)
                || u32::try_from(next_total).is_err()
            {
                let _ = write_ws_close_frame(writer, WS_CLOSE_MESSAGE_TOO_BIG, "Message too big")
                    .await;
                return WsLoopAction::Close;
            }
            frag.buffer.extend_from_slice(&frame.payload);
            if frame.fin {
                frag.opcode = None;
                let assembled = core::mem::take(&mut frag.buffer);
                deliver_ws_data_message(ctx, writer, req_id, active_opcode, assembled).await
            } else {
                WsLoopAction::Continue
            }
        }
        _ => {
            let _ = write_ws_close_frame(writer, WS_CLOSE_PROTOCOL_ERROR, "Unknown opcode").await;
            WsLoopAction::Close
        }
    }
}

/// Remove `req_id` from `ws_sessions` and emit [`MandrillEventKind::WsDisconnect`] onto [`EventRing`].
async fn finish_websocket_session(ctx: &ConnectionContext, req_id: u64) {
    {
        let mut guard = ctx.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let _ = guard.ws_sessions.remove(&req_id);
        drop(guard);
    }
    if let Ok(queue) = ctx.env.event_ring.try_clone_queue() {
        let disconnect = MandrillEvent {
            kind: MandrillEventKind::WsDisconnect as u32,
            status: MandrillStatus::Ok.as_i32(),
            op_id: 0,
            resource_id: req_id,
            aux_id: 0,
            flags: 0,
            payload_len: 0,
            payload_ptr: core::ptr::null(),
            trace_id_hi: 0,
            trace_id_lo: 0,
        };
        let _ = EventRing::push_async(queue, disconnect).await;
    }
}

/// Owned wakeup result returned from multiplexing socket reads, outbound queue, and shutdown.
enum WsSelectStep {
    ReadDone(std::io::Result<usize>),
    Outbound(Option<WsOutboundMessage>),
    Shutdown,
}

/// Parse and dispatch all complete RFC 6455 frames currently buffered in `read_buf`.
async fn drain_ws_frames(
    ctx: &ConnectionContext,
    writer: &mut tokio::net::tcp::WriteHalf<'_>,
    req_id: u64,
    max_frame_bytes: usize,
    read_buf: &mut BytesMut,
    frag: &mut WsFragmentState,
) -> WsLoopAction {
    loop {
        match try_parse_ws_frame(read_buf, max_frame_bytes) {
            Ok(WsParseStep::Incomplete) => {
                if max_frame_bytes > 0
                    && read_buf.len() > max_frame_bytes.saturating_add(WS_MAX_HEADER_BYTES)
                {
                    let _ =
                        write_ws_close_frame(writer, WS_CLOSE_MESSAGE_TOO_BIG, "Message too big")
                            .await;
                    return WsLoopAction::Close;
                }
                return WsLoopAction::Continue;
            }
            Ok(WsParseStep::Frame(frame)) => {
                read_buf.advance(frame.consumed);
                if matches!(
                    handle_ws_frame(ctx, writer, req_id, max_frame_bytes, frag, frame).await,
                    WsLoopAction::Close
                ) {
                    return WsLoopAction::Close;
                }
            }
            Err(WsFrameError::MessageTooBig) => {
                let _ =
                    write_ws_close_frame(writer, WS_CLOSE_MESSAGE_TOO_BIG, "Message too big").await;
                return WsLoopAction::Close;
            }
            Err(WsFrameError::ProtocolError) => {
                let _ =
                    write_ws_close_frame(writer, WS_CLOSE_PROTOCOL_ERROR, "Protocol error").await;
                return WsLoopAction::Close;
            }
        }
    }
}

/// Drive a full-duplex RFC 6455 `WebSocket` session over an upgraded `TcpStream` purely on Tokio.
///
/// Cancellation-safe read buffering via [`BytesMut`] ensures outbound frames multiplexed with
/// inbound reads never lose partial wire bytes.
async fn run_websocket_session(
    stream: &mut TcpStream,
    ctx: &ConnectionContext,
    req_id: u64,
    mut rx: mpsc::UnboundedReceiver<WsOutboundMessage>,
    shutdown_rx: &mut watch::Receiver<bool>,
    max_frame_bytes: usize,
    leftover: &[u8],
) {
    let (mut read_half, mut write_half) = stream.split();
    let mut read_buf = BytesMut::new();
    if !leftover.is_empty() {
        read_buf.extend_from_slice(leftover);
    }
    let mut frag = WsFragmentState {
        opcode: None,
        buffer: Vec::new(),
    };

    loop {
        if matches!(
            drain_ws_frames(
                ctx,
                &mut write_half,
                req_id,
                max_frame_bytes,
                &mut read_buf,
                &mut frag,
            )
            .await,
            WsLoopAction::Close
        ) {
            break;
        }

        if *shutdown_rx.borrow() {
            break;
        }

        let step = {
            let read_fut = pin!(read_half.read_buf(&mut read_buf));
            let recv_fut = pin!(rx.recv());
            let stop_fut = pin!(shutdown_rx.changed());
            let ctrl_fut = pin!(select(recv_fut, stop_fut));
            match select(read_fut, ctrl_fut).await {
                Either::Left((res, _)) => WsSelectStep::ReadDone(res),
                Either::Right((Either::Left((msg, _)), _)) => WsSelectStep::Outbound(msg),
                Either::Right((Either::Right((_, _)), _)) => WsSelectStep::Shutdown,
            }
        };

        match step {
            WsSelectStep::ReadDone(Ok(0) | Err(_))
            | WsSelectStep::Outbound(None)
            | WsSelectStep::Shutdown => {
                break;
            }
            WsSelectStep::ReadDone(Ok(_)) => {}
            WsSelectStep::Outbound(Some(outbound)) => match outbound {
                WsOutboundMessage::Text(text) => {
                    if write_ws_frame(&mut write_half, WS_OPCODE_TEXT, text.as_bytes())
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                WsOutboundMessage::Binary(bytes) => {
                    if write_ws_frame(&mut write_half, WS_OPCODE_BINARY, &bytes)
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                WsOutboundMessage::Close(code, reason) => {
                    let _ = write_ws_close_frame(&mut write_half, code, &reason).await;
                    break;
                }
            },
        }
    }

    finish_websocket_session(ctx, req_id).await;
}

/// Parse an `HTTP/1.1` request start line into `(Method, path, query)`.
fn parse_request_line(line: &str) -> Result<(Method, String, String), StatusCode> {
    let request_line = line.trim_end_matches(['\r', '\n']);
    let mut parts = request_line.split(' ');
    let method_str = parts.next().ok_or(StatusCode::BAD_REQUEST)?;
    let target = parts.next().ok_or(StatusCode::BAD_REQUEST)?;
    let version = parts.next().ok_or(StatusCode::BAD_REQUEST)?;
    if parts.next().is_some() || !matches!(version, "HTTP/1.1" | "HTTP/1.0") {
        return Err(StatusCode::BAD_REQUEST);
    }
    let method = Method::from_bytes(method_str.as_bytes()).map_err(|_| StatusCode::BAD_REQUEST)?;
    if !target.starts_with('/') || target.contains('\0') {
        return Err(StatusCode::BAD_REQUEST);
    }
    let (path, query) = target.split_once('?').map_or_else(
        || (target.to_owned(), String::new()),
        |(p, q)| (p.to_owned(), q.to_owned()),
    );
    Ok((method, path, query))
}

/// Read and validate `HTTP/1.1` headers up to the blank terminator line.
async fn read_http1_headers(
    reader: &mut BufReader<&mut TcpStream>,
    initial_bytes: usize,
    max_bytes: usize,
) -> Result<(Vec<(String, String)>, Option<usize>, bool), StatusCode> {
    let mut headers = Vec::new();
    let mut line = String::new();
    let mut total = initial_bytes;
    let mut content_length: Option<usize> = None;
    let mut is_chunked = false;

    loop {
        line.clear();
        let read_len = reader
            .read_line(&mut line)
            .await
            .map_err(|_| StatusCode::BAD_REQUEST)?;
        if read_len == 0 {
            return Err(StatusCode::BAD_REQUEST);
        }
        total = total.saturating_add(read_len);
        if max_bytes > 0 && total > max_bytes {
            return Err(StatusCode::REQUEST_HEADER_FIELDS_TOO_LARGE);
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            break;
        }
        let (raw_name, raw_val) = trimmed.split_once(':').ok_or(StatusCode::BAD_REQUEST)?;
        let name = raw_name.trim();
        let value = raw_val.trim();
        HeaderName::from_bytes(name.as_bytes()).map_err(|_| StatusCode::BAD_REQUEST)?;
        HeaderValue::from_str(value).map_err(|_| StatusCode::BAD_REQUEST)?;

        if name.eq_ignore_ascii_case("content-length") {
            let parsed_len = value.parse::<usize>().map_err(|_| StatusCode::BAD_REQUEST)?;
            if content_length.is_some_and(|prev| prev != parsed_len) {
                return Err(StatusCode::BAD_REQUEST);
            }
            content_length = Some(parsed_len);
        } else if name.eq_ignore_ascii_case("transfer-encoding")
            && value.to_ascii_lowercase().contains("chunked")
        {
            is_chunked = true;
        }
        headers.push((name.to_owned(), value.to_owned()));
    }

    if is_chunked && content_length.is_some() {
        return Err(StatusCode::BAD_REQUEST);
    }
    Ok((headers, content_length, is_chunked))
}

/// Read and validate one `HTTP/1.1` request (request line, headers, fixed or chunked body),
/// returning any trailing bytes already buffered in the `BufReader` (for pipelined `WebSocket` frames).
async fn read_http1_request(
    stream: &mut TcpStream,
    max_bytes: usize,
) -> Result<Option<(ParsedInboundRequest, Vec<u8>)>, StatusCode> {
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    let first_read = reader
        .read_line(&mut line)
        .await
        .map_err(|_| StatusCode::BAD_REQUEST)?;
    if first_read == 0 {
        return Ok(None);
    }
    if max_bytes > 0 && first_read > max_bytes {
        return Err(StatusCode::URI_TOO_LONG);
    }

    let (method, path, query) = parse_request_line(&line)?;
    let (headers, content_length, is_chunked) =
        read_http1_headers(&mut reader, first_read, max_bytes).await?;

    let body = if is_chunked {
        read_chunked_body(&mut reader, max_bytes).await?
    } else if let Some(len) = content_length {
        if max_bytes > 0 && len > max_bytes {
            return Err(StatusCode::PAYLOAD_TOO_LARGE);
        }
        let mut buf = vec![0_u8; len];
        reader
            .read_exact(&mut buf)
            .await
            .map_err(|_| StatusCode::BAD_REQUEST)?;
        buf
    } else {
        Vec::new()
    };

    let is_websocket = is_websocket_upgrade(&method, &headers);
    let secure_transport = has_https_forwarded_proto(&headers);
    let leftover = reader.buffer().to_vec();

    Ok(Some((
        ParsedInboundRequest {
            method,
            path,
            query,
            headers,
            body,
            is_websocket,
            secure_transport,
        },
        leftover,
    )))
}

/// Decode an `HTTP/1.1` `Transfer-Encoding: chunked` body up to `max_bytes`.
async fn read_chunked_body(
    reader: &mut BufReader<&mut TcpStream>,
    max_bytes: usize,
) -> Result<Vec<u8>, StatusCode> {
    let mut body = Vec::new();
    let mut size_line = String::new();
    loop {
        size_line.clear();
        let n = reader
            .read_line(&mut size_line)
            .await
            .map_err(|_| StatusCode::BAD_REQUEST)?;
        if n == 0 {
            return Err(StatusCode::BAD_REQUEST);
        }
        let hex_part = size_line
            .trim_end_matches(['\r', '\n'])
            .split(';')
            .next()
            .unwrap_or("")
            .trim();
        let chunk_len = usize::from_str_radix(hex_part, 16).map_err(|_| StatusCode::BAD_REQUEST)?;
        if chunk_len == 0 {
            loop {
                size_line.clear();
                let t = reader
                    .read_line(&mut size_line)
                    .await
                    .map_err(|_| StatusCode::BAD_REQUEST)?;
                if t == 0 || size_line.trim_end_matches(['\r', '\n']).is_empty() {
                    break;
                }
            }
            break;
        }
        let next_total = body
            .len()
            .checked_add(chunk_len)
            .ok_or(StatusCode::PAYLOAD_TOO_LARGE)?;
        if max_bytes > 0 && next_total > max_bytes {
            return Err(StatusCode::PAYLOAD_TOO_LARGE);
        }
        let start = body.len();
        body.resize(next_total, 0);
        if let Some(dst) = body.get_mut(start..next_total) {
            reader
                .read_exact(dst)
                .await
                .map_err(|_| StatusCode::BAD_REQUEST)?;
        }
        let mut crlf = [0_u8; 2];
        reader
            .read_exact(&mut crlf)
            .await
            .map_err(|_| StatusCode::BAD_REQUEST)?;
        if crlf != *b"\r\n" {
            return Err(StatusCode::BAD_REQUEST);
        }
    }
    Ok(body)
}

/// Write a simple plain-text `HTTP/1.1` error response before request admission.
async fn write_simple_error_response(
    stream: &mut TcpStream,
    status: StatusCode,
) -> std::io::Result<()> {
    let reason = status.canonical_reason().unwrap_or("Error");
    let body = reason.as_bytes();
    let head = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        status.as_u16(),
        reason,
        body.len()
    );
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(body).await?;
    stream.flush().await
}

/// Write a finite `HTTP/1.1` response head + optional body to `stream`.
async fn write_finite_http1_response(
    stream: &mut TcpStream,
    resp: &PreparedHttpResponse,
) -> std::io::Result<()> {
    let status = StatusCode::from_u16(resp.status_code).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    let reason = status.canonical_reason().unwrap_or("OK");
    let mut head = format!("HTTP/1.1 {} {}\r\n", status.as_u16(), reason);
    for (name, val) in &resp.headers {
        if !name.eq_ignore_ascii_case("content-length")
            && !name.eq_ignore_ascii_case("transfer-encoding")
            && !name.eq_ignore_ascii_case("connection")
        {
            head.push_str(name);
            head.push_str(": ");
            head.push_str(val);
            head.push_str("\r\n");
        }
    }
    if !matches!(resp.status_code, 100..=199 | 204 | 304) {
        let _ = write!(head, "Content-Length: {}\r\n", resp.body.len());
    }
    head.push_str("Connection: close\r\n\r\n");
    stream.write_all(head.as_bytes()).await?;
    if !resp.suppress_body && !resp.body.is_empty() {
        stream.write_all(&resp.body).await?;
    }
    stream.flush().await
}

/// Write `HTTP/1.1` status + headers for chunked streaming or `101` `WebSocket` upgrade.
async fn write_http1_head_only(
    stream: &mut TcpStream,
    status_code: u16,
    headers: &[(String, String)],
    chunked: bool,
) -> std::io::Result<()> {
    let status = StatusCode::from_u16(status_code).unwrap_or(StatusCode::OK);
    let reason = status.canonical_reason().unwrap_or("OK");
    let mut head = format!("HTTP/1.1 {} {}\r\n", status.as_u16(), reason);
    for (name, val) in headers {
        if chunked
            && (name.eq_ignore_ascii_case("content-length")
                || name.eq_ignore_ascii_case("transfer-encoding")
                || name.eq_ignore_ascii_case("connection"))
        {
            continue;
        }
        head.push_str(name);
        head.push_str(": ");
        head.push_str(val);
        head.push_str("\r\n");
    }
    if chunked {
        head.push_str("Transfer-Encoding: chunked\r\nConnection: close\r\n");
    }
    head.push_str("\r\n");
    stream.write_all(head.as_bytes()).await?;
    stream.flush().await
}

/// Write a single `HTTP/1.1` chunked-encoding frame (`<hex-len>\r\n<bytes>\r\n`) and flush.
async fn write_chunked_frame(stream: &mut TcpStream, chunk: &[u8]) -> std::io::Result<()> {
    if chunk.is_empty() {
        return Ok(());
    }
    let header = format!("{:x}\r\n", chunk.len());
    stream.write_all(header.as_bytes()).await?;
    stream.write_all(chunk).await?;
    stream.write_all(b"\r\n").await?;
    stream.flush().await
}

/// Return whether `headers` contains `name` (ASCII case-insensitive).
#[must_use]
fn has_header_ci(headers: &[(String, String)], name: &str) -> bool {
    headers.iter().any(|(k, _)| k.eq_ignore_ascii_case(name))
}

/// Lookup the first header value matching `name` (ASCII case-insensitive).
#[must_use]
fn find_header_ci<'a>(headers: &'a [(String, String)], name: &str) -> Option<&'a str> {
    headers
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case(name))
        .map(|(_, v)| v.as_str())
}

/// Append a token into the `Vary` header without duplicating an existing token.
fn append_vary_token(headers: &mut Vec<(String, String)>, token: &str) {
    for (name, val) in headers.iter_mut() {
        if name.eq_ignore_ascii_case("vary") {
            let already = val
                .split(',')
                .any(|part| part.trim().eq_ignore_ascii_case(token));
            if !already {
                if !val.trim().is_empty() {
                    val.push_str(", ");
                }
                val.push_str(token);
            }
            return;
        }
    }
    headers.push(("vary".to_owned(), token.to_owned()));
}

/// Return whether an `Accept-Encoding` header advertises `zstd` with non-zero weight.
#[must_use]
fn accepts_zstd(accept_encoding: &str) -> bool {
    for entry in accept_encoding.split(',') {
        let mut parts = entry.split(';');
        let Some(coding) = parts.next().map(str::trim) else {
            continue;
        };
        if !coding.eq_ignore_ascii_case("zstd") {
            continue;
        }
        let mut rejected = false;
        for param in parts {
            if let Some(q_val) = param
                .trim()
                .strip_prefix("q=")
                .or_else(|| param.trim().strip_prefix("Q="))
                && matches!(q_val.trim(), "0" | "0.0" | "0.00" | "0.000")
            {
                rejected = true;
            }
        }
        if !rejected {
            return true;
        }
    }
    false
}

/// Detect an RFC 6455 `WebSocket` upgrade request.
#[must_use]
fn is_websocket_upgrade(method: &Method, headers: &[(String, String)]) -> bool {
    if *method != Method::GET {
        return false;
    }
    let upgrade_ws = find_header_ci(headers, "upgrade")
        .is_some_and(|v| v.trim().eq_ignore_ascii_case("websocket"));
    let conn_upgrade = find_header_ci(headers, "connection").is_some_and(|v| {
        v.split(',')
            .any(|tok| tok.trim().eq_ignore_ascii_case("upgrade"))
    });
    let has_key = find_header_ci(headers, "sec-websocket-key").is_some_and(|v| !v.trim().is_empty());
    upgrade_ws && conn_upgrade && has_key
}

/// Return whether `X-Forwarded-Proto` explicitly indicates `https`.
#[must_use]
fn has_https_forwarded_proto(headers: &[(String, String)]) -> bool {
    find_header_ci(headers, "x-forwarded-proto")
        .is_some_and(|v| v.trim().eq_ignore_ascii_case("https"))
}

/// Parse a W3C `traceparent` header (`00-<32-hex-trace-id>-<16-hex-span-id>-<2-hex-flags>`).
#[must_use]
fn parse_w3c_traceparent(raw: &str) -> Option<(u64, u64)> {
    let mut parts = raw.trim().split('-');
    let version = parts.next()?;
    let trace_hex = parts.next()?;
    let span_hex = parts.next()?;
    let flags_hex = parts.next()?;
    if parts.next().is_some()
        || version.len() != 2
        || trace_hex.len() != 32
        || span_hex.len() != 16
        || flags_hex.len() != 2
    {
        return None;
    }
    let hi = u64::from_str_radix(trace_hex.get(..16)?, 16).ok()?;
    let lo = u64::from_str_radix(trace_hex.get(16..32)?, 16).ok()?;
    if hi == 0 && lo == 0 {
        return None;
    }
    Some((hi, lo))
}

/// Compute RFC 6455 `Sec-WebSocket-Accept = Base64(SHA-1(key || WEBSOCKET_ACCEPT_GUID))`.
#[must_use]
fn compute_websocket_accept(key: &str) -> String {
    let mut input = Vec::with_capacity(key.len() + WEBSOCKET_ACCEPT_GUID.len());
    input.extend_from_slice(key.as_bytes());
    input.extend_from_slice(WEBSOCKET_ACCEPT_GUID);
    let digest = sha1_digest(&input);
    base64_encode(&digest)
}

/// RFC 3174 SHA-1 digest used solely for RFC 6455 `Sec-WebSocket-Accept` handshake computation.
#[must_use]
fn sha1_digest(data: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;

    let bit_len = u64::try_from(data.len()).unwrap_or(0).wrapping_mul(8);
    let mut msg = data.to_vec();
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    let (blocks, _rem) = msg.as_chunks::<64>();
    for block in blocks {
        let mut schedule = [0_u32; 80];
        let (words, _word_rem) = block.as_chunks::<4>();
        for (idx, word) in words.iter().enumerate() {
            if let Some(slot) = schedule.get_mut(idx) {
                *slot = u32::from_be_bytes(*word);
            }
        }
        for idx in 16..80 {
            let val = schedule.get(idx - 3).copied().unwrap_or(0)
                ^ schedule.get(idx - 8).copied().unwrap_or(0)
                ^ schedule.get(idx - 14).copied().unwrap_or(0)
                ^ schedule.get(idx - 16).copied().unwrap_or(0);
            if let Some(slot) = schedule.get_mut(idx) {
                *slot = val.rotate_left(1);
            }
        }

        let (mut st_a, mut st_b, mut st_c, mut st_d, mut st_e) = (h0, h1, h2, h3, h4);
        for (round, &word) in schedule.iter().enumerate() {
            let (mix, k_const) = match round {
                0..=19 => ((st_b & st_c) | ((!st_b) & st_d), 0x5A82_7999_u32),
                20..=39 => (st_b ^ st_c ^ st_d, 0x6ED9_EBA1_u32),
                40..=59 => ((st_b & st_c) | (st_b & st_d) | (st_c & st_d), 0x8F1B_BCDC_u32),
                _ => (st_b ^ st_c ^ st_d, 0xCA62_C1D6_u32),
            };
            let temp = st_a
                .rotate_left(5)
                .wrapping_add(mix)
                .wrapping_add(st_e)
                .wrapping_add(k_const)
                .wrapping_add(word);
            st_e = st_d;
            st_d = st_c;
            st_c = st_b.rotate_left(30);
            st_b = st_a;
            st_a = temp;
        }
        h0 = h0.wrapping_add(st_a);
        h1 = h1.wrapping_add(st_b);
        h2 = h2.wrapping_add(st_c);
        h3 = h3.wrapping_add(st_d);
        h4 = h4.wrapping_add(st_e);
    }

    let mut out = [0_u8; 20];
    for (idx, word) in [h0, h1, h2, h3, h4].iter().enumerate() {
        let bytes = word.to_be_bytes();
        if let Some(dst) = out.get_mut(idx * 4..idx * 4 + 4) {
            dst.copy_from_slice(&bytes);
        }
    }
    out
}

/// Validate that `raw_source_url` (`Origin` or `Referer` header) has the same RFC 3986
/// `(host, effective_port)` authority as `raw_host` (`Host` header) for CSRF same-origin checks.
///
/// Supports IPv6 bracketed hosts (`[::1]:8443`), case-insensitive schemes/hosts, rejects userinfo
/// (`user@host`) and non-`http`/`https` schemes, and normalizes scheme default ports (`:80` / `:443`).
#[must_use]
pub fn check_same_origin(raw_host: &str, raw_source_url: &str) -> bool {
    let host_trimmed = raw_host.trim();
    let source_trimmed = raw_source_url.trim();
    if host_trimmed.is_empty()
        || source_trimmed.is_empty()
        || host_trimmed.contains('@')
        || host_trimmed.bytes().any(|b| b.is_ascii_whitespace())
    {
        return false;
    }
    let Ok(host_auth) = host_trimmed.parse::<http::uri::Authority>() else {
        return false;
    };
    let Ok(source_uri) = source_trimmed.parse::<http::Uri>() else {
        return false;
    };
    let Some(scheme) = source_uri.scheme_str() else {
        return false;
    };
    let default_port: u16 = if scheme.eq_ignore_ascii_case("https") {
        443
    } else if scheme.eq_ignore_ascii_case("http") {
        80
    } else {
        return false;
    };
    let Some(source_auth) = source_uri.authority() else {
        return false;
    };
    if source_auth.as_str().contains('@') {
        return false;
    }
    if !source_auth.host().eq_ignore_ascii_case(host_auth.host()) {
        return false;
    }
    let source_port = source_auth.port_u16().unwrap_or(default_port);
    let host_port = host_auth.port_u16().unwrap_or(default_port);
    source_port == host_port
}

/// Standard RFC 4648 Base64 encoding used for `Sec-WebSocket-Accept`.
#[must_use]
fn base64_encode(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b0 = usize::from(chunk.first().copied().unwrap_or(0));
        let b1 = usize::from(chunk.get(1).copied().unwrap_or(0));
        let b2 = usize::from(chunk.get(2).copied().unwrap_or(0));
        let n = (b0 << 16) | (b1 << 8) | b2;
        if let Some(&c0) = TABLE.get((n >> 18) & 0x3F) {
            out.push(char::from(c0));
        }
        if let Some(&c1) = TABLE.get((n >> 12) & 0x3F) {
            out.push(char::from(c1));
        }
        if chunk.len() > 1 {
            if let Some(&c2) = TABLE.get((n >> 6) & 0x3F) {
                out.push(char::from(c2));
            }
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            if let Some(&c3) = TABLE.get(n & 0x3F) {
                out.push(char::from(c3));
            }
        } else {
            out.push('=');
        }
    }
    out
}
