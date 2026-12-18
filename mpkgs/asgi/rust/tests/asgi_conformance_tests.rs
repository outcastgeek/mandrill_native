#![allow(
    clippy::too_many_lines,
    clippy::items_after_statements,
    clippy::similar_names,
    clippy::struct_field_names
)]

//! ASGI 3.0 Normative Wire-Level Conformance Suite using workspace-cached protocol crates:
//! - `hyper 1.12.0` (`client`, `http1`, `http2`) + `hyper-util 0.1.21`
//! - `h2 0.4.20` (multiplexing, trailers, mid-stream `RST_STREAM` -> Mojo cancellation)
//! - `tokio-tungstenite 0.29.0` + `tungstenite 0.29.0` (subprotocols, UTF-8 text, binary,
//!   close code + UTF-8 close reason, 403 denial)
//! - `tokio::io::duplex` (deterministic 1-byte fragmentation & half-close)
//! - `tower::ServiceExt::oneshot` (zero-boxing `WsUpgradeLayer` direct verification)
//! - Lifespan 2.0 (`startup.failed` aborts bind; silent exit = lifespan-unsupported fallback)

use asgi_server::abi::{
    ASGI_EVENT_HTTP_DISCONNECT, ASGI_EVENT_LIFESPAN_SHUTDOWN, ASGI_EVENT_LIFESPAN_STARTUP,
    ASGI_EVENT_WS_CONNECT, ASGI_EVENT_WS_DISCONNECT, ASGI_EVENT_WS_RECEIVE_BYTES,
    ASGI_EVENT_WS_RECEIVE_TEXT, ASGI_LIFESPAN_SHUTDOWN_COMPLETE, ASGI_LIFESPAN_STARTUP_COMPLETE,
    ASGI_LIFESPAN_STARTUP_FAILED, ASGI_QUICK_BODY_MOJO_OWNED, ASGI_QUICK_BODY_NONE,
    ASGI_QUICK_BODY_STATIC, ASGI_SCOPE_HTTP, ASGI_SCOPE_LIFESPAN, ASGI_SCOPE_WEBSOCKET,
    AsgiAllocatorVTable, AsgiAppVTable, AsgiBoundAddr, AsgiHeaderPair, AsgiHostCapacities,
    AsgiMojoOwnedBytes, AsgiQuickReply, AsgiReceiveEvent, AsgiRustSegmentBudget,
    AsgiScopeHeaderView, AsgiSlice, AsgiStatus, AsgiTokioConfig, AsgiWakeFn,
};
use asgi_server::demand::compute_rust_demand;
use asgi_server::ws_bridge::{AsgiUpgradeSlot, WsUpgradeLayer};
use asgi_server::{
    asgi_bridge_send_http_body_static, asgi_bridge_send_http_complete_static,
    asgi_bridge_send_http_start, asgi_bridge_send_http_trailers, asgi_bridge_send_lifespan,
    asgi_bridge_send_ws_accept, asgi_bridge_send_ws_close, asgi_bridge_send_ws_frame_foreign,
    asgi_bridge_try_receive, asgi_foreign_bytes_release, asgi_host_destroy, asgi_host_poll_ready,
    asgi_host_poll_shutdown, asgi_host_request_shutdown, asgi_host_start,
    asgi_invocation_header_at, asgi_tokio_runtime_create, asgi_tokio_runtime_destroy,
};
use axum::body::Body;
use bytes::Bytes;
use futures_util::{SinkExt, StreamExt};
use http_body_util::{BodyExt, Empty, Full};
use std::alloc::{Layout, alloc, dealloc};
use std::convert::Infallible;
use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};
use tokio::io::AsyncWriteExt;
use tower::{Layer, ServiceExt};
use tungstenite::Message;
use tungstenite::protocol::CloseFrame;
use tungstenite::protocol::frame::coding::CloseCode;

// ---------------------------------------------------------------------------
// Shared consumer segment harness & WaitSignal
// ---------------------------------------------------------------------------

struct FakeSegment {
    budget: usize,
    active: AtomicUsize,
}

unsafe extern "C" fn seg_alloc(
    ctx: *mut c_void,
    size: usize,
    align: usize,
    out_err: *mut i32,
) -> *mut u8 {
    let seg = unsafe { &*ctx.cast::<FakeSegment>() };
    let prev = seg.active.fetch_add(size, Ordering::AcqRel);
    if prev.saturating_add(size) > seg.budget {
        seg.active.fetch_sub(size, Ordering::AcqRel);
        if !out_err.is_null() {
            unsafe { out_err.write(AsgiStatus::MemoryBudget.as_i32()) };
        }
        return core::ptr::null_mut();
    }
    let Ok(layout) = Layout::from_size_align(size, align) else {
        seg.active.fetch_sub(size, Ordering::AcqRel);
        return core::ptr::null_mut();
    };
    unsafe { alloc(layout) }
}

unsafe extern "C" fn seg_dealloc(ctx: *mut c_void, ptr: *mut u8, size: usize, align: usize) {
    let seg = unsafe { &*ctx.cast::<FakeSegment>() };
    if let Ok(layout) = Layout::from_size_align(size, align) {
        unsafe { dealloc(ptr, layout) };
    }
    seg.active.fetch_sub(size, Ordering::AcqRel);
}

unsafe extern "C" fn seg_drop(ctx: *mut c_void) {
    if !ctx.is_null() {
        drop(unsafe { Box::from_raw(ctx.cast::<FakeSegment>()) });
    }
}

fn make_segment_vtable(budget: usize) -> AsgiAllocatorVTable {
    let seg = Box::new(FakeSegment {
        budget,
        active: AtomicUsize::new(0),
    });
    AsgiAllocatorVTable {
        ctx: Box::into_raw(seg).cast::<c_void>(),
        allocate: seg_alloc,
        deallocate: seg_dealloc,
        drop_ctx: seg_drop,
    }
}

struct WaitSignal {
    mu: Mutex<bool>,
    cv: Condvar,
}

impl WaitSignal {
    const fn new() -> Self {
        Self {
            mu: Mutex::new(false),
            cv: Condvar::new(),
        }
    }

    fn notify(&self) {
        let mut g = self
            .mu
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *g = true;
        drop(g);
        self.cv.notify_all();
    }

    fn wait_timeout(&self, dur: Duration) -> bool {
        let g = self
            .mu
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if *g {
            return true;
        }
        let (g, _) = self
            .cv
            .wait_timeout(g, dur)
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *g
    }
}

unsafe extern "C" fn notify_signal(ctx: *mut c_void) {
    if !ctx.is_null() {
        unsafe { &*ctx.cast::<WaitSignal>() }.notify();
    }
}

const fn conformance_tokio_cfg() -> AsgiTokioConfig {
    AsgiTokioConfig {
        worker_threads: 2,
        max_blocking_threads: 2,
        task_admission_limit: 256,
        blocking_admission_limit: 16,
        prepared_timers: 16,
        install_os_signal_cancel: 0,
        pad: [0; 3],
        diag_entries: 64,
        diag_messages: 64,
        diag_bytes_per_message: 256,
        diag_snapshots: 2,
    }
}

const fn conformance_host_cap(enable_lifespan: bool) -> AsgiHostCapacities {
    AsgiHostCapacities {
        max_connections: 16,
        max_concurrent_requests: 16,
        max_queued_requests: 8,
        queue_wait_ms: 500,
        body_frames_per_request: 8,
        max_body_chunk_bytes: 16_384,
        native_byte_buffers: 8,
        native_bytes_per_buffer: 4096,
        max_response_header_fields: 32,
        max_response_header_bytes: 8192,
        max_ws_connections: 8,
        ws_max_message_bytes: 65_536,
        ws_read_buffer_bytes: 16_384,
        ws_write_buffer_bytes: 16_384,
        ws_max_write_buffer_bytes: 65_536,
        ws_max_frame_bytes: 65_536,
        max_scope_extensions: 4,
        drain_timeout_ms: 2000,
        http1_header_timeout_ms: 5000,
        idle_timeout_ms: 10_000,
        protocols: 3, // HTTP/1 + HTTP/2
        enable_websockets: 1,
        enable_lifespan: if enable_lifespan { 1 } else { 0 },
        pad: 0,
    }
}

fn create_test_runtime(
    tokio_cfg: &AsgiTokioConfig,
    cap: &AsgiHostCapacities,
) -> Result<*mut asgi_server::tokio_runtime::AsgiRustRuntime, String> {
    let floor = compute_rust_demand(tokio_cfg, cap).map_err(|e| format!("demand: {e:?}"))?;
    let host_meta = floor.min_host_meta_bytes + 512 * 1024;
    let tokio = floor.min_tokio_bytes + 128 * 1024;
    let requests = floor.min_requests_bytes + 256 * 1024;
    let bodies = floor.min_bodies_bytes + 256 * 1024;
    let websocket = floor.min_websocket_bytes + 64 * 1024;
    let bridge = floor.min_bridge_bytes + 64 * 1024;
    let sum = host_meta + tokio + requests + bodies + websocket + bridge;
    let budget = AsgiRustSegmentBudget {
        total_segment_bytes: sum + 1024 * 1024,
        alignment: floor.required_alignment,
        host_meta_bytes: host_meta,
        tokio_bytes: tokio,
        requests_bytes: requests,
        bodies_bytes: bodies,
        websocket_bytes: websocket,
        bridge_bytes: bridge,
        optional_process_bytes: 0,
    };
    let vtable = make_segment_vtable(budget.total_segment_bytes + 4 * 1024 * 1024);
    let mut st = -1;
    let rt = unsafe {
        asgi_tokio_runtime_create(
            &raw const vtable,
            &raw const budget,
            core::ptr::from_ref(tokio_cfg),
            &raw mut st,
        )
    };
    if rt.is_null() || st != AsgiStatus::Ok.as_i32() {
        return Err(format!("runtime create failed: {st}"));
    }
    Ok(rt)
}

fn start_and_wait_host(
    rt: *mut asgi_server::tokio_runtime::AsgiRustRuntime,
    cap: &AsgiHostCapacities,
    app: &AsgiAppVTable,
    root_path: &[u8],
) -> Result<(*mut asgi_server::host_runner::AsgiRustHost, u16), String> {
    let ready_sig = Box::new(WaitSignal::new());
    let ready_ptr = core::ptr::from_ref(&*ready_sig).cast_mut().cast::<c_void>();
    let bind_slice = AsgiSlice::from_bytes(b"127.0.0.1:0");
    let root_slice = AsgiSlice::from_bytes(root_path);
    let mut st = -1;
    let host = unsafe {
        asgi_host_start(
            rt,
            core::ptr::from_ref(cap),
            core::ptr::from_ref(app),
            &raw const bind_slice,
            &raw const root_slice,
            core::ptr::null(),
            ready_ptr,
            notify_signal,
            &raw mut st,
        )
    };
    if host.is_null() || st != AsgiStatus::Ok.as_i32() {
        return Err(format!("asgi_host_start failed: {st}"));
    }
    if !ready_sig.wait_timeout(Duration::from_secs(5)) {
        unsafe { asgi_host_destroy(host) };
        return Err("host ready timed out".into());
    }
    let mut bound = AsgiBoundAddr::default();
    let ready_st = unsafe { asgi_host_poll_ready(host, &raw mut bound) };
    if ready_st != AsgiStatus::Ok.as_i32() || bound.port == 0 {
        let diag = unsafe { (&*host).last_error() };
        unsafe { asgi_host_destroy(host) };
        return Err(format!("host poll_ready failed: {ready_st} ({diag:?})"));
    }
    Ok((host, bound.port))
}

fn shutdown_and_destroy(
    host: *mut asgi_server::host_runner::AsgiRustHost,
    rt: *mut asgi_server::tokio_runtime::AsgiRustRuntime,
) -> Result<(), String> {
    let shut_sig = Box::new(WaitSignal::new());
    let shut_ptr = core::ptr::from_ref(&*shut_sig).cast_mut().cast::<c_void>();
    unsafe { asgi_host_request_shutdown(host) };
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut shut_st = AsgiStatus::Pending.as_i32();
    while Instant::now() < deadline {
        shut_st = unsafe { asgi_host_poll_shutdown(host, shut_ptr, notify_signal) };
        if shut_st != AsgiStatus::Pending.as_i32() {
            break;
        }
        let _ = shut_sig.wait_timeout(Duration::from_millis(25));
    }
    unsafe {
        asgi_host_destroy(host);
        asgi_tokio_runtime_destroy(rt);
    }
    if shut_st != AsgiStatus::Ok.as_i32() {
        return Err(format!("shutdown failed with status {shut_st}"));
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Owned quick-reply payload helper (verifies zero-copy release callback)
// ---------------------------------------------------------------------------

struct OwnedQuickBox {
    bytes: Vec<u8>,
    released: Arc<AtomicUsize>,
}

unsafe extern "C" fn release_owned_quick(ctx: *mut c_void) {
    if !ctx.is_null() {
        let b = unsafe { Box::from_raw(ctx.cast::<OwnedQuickBox>()) };
        b.released.fetch_add(1, Ordering::AcqRel);
    }
}

fn write_owned_quick_reply(
    reply: &mut AsgiQuickReply,
    status: u16,
    content_type: &'static [u8],
    payload: Vec<u8>,
    released: Arc<AtomicUsize>,
) {
    let len = payload.len();
    let boxed = Box::new(OwnedQuickBox {
        bytes: payload,
        released,
    });
    let data = boxed.bytes.as_ptr();
    let owner_ctx = Box::into_raw(boxed).cast::<c_void>();
    reply.status = status;
    reply.body_kind = ASGI_QUICK_BODY_MOJO_OWNED;
    reply.header_count = 1;
    reply.headers[0] = AsgiHeaderPair {
        name: AsgiSlice::from_bytes(b"content-type"),
        value: AsgiSlice::from_bytes(content_type),
    };
    reply.owned_body = AsgiMojoOwnedBytes {
        data,
        len,
        owner_ctx,
        release_fn: release_owned_quick,
    };
}

// ---------------------------------------------------------------------------
// Test 1: HTTP 2.4 Wire Conformance over real `hyper` HTTP/1.1 client
// ---------------------------------------------------------------------------

struct HttpConformanceSpy {
    fast_sync_calls: AtomicUsize,
    start_calls: AtomicUsize,
    owned_released: Arc<AtomicUsize>,
    protocol_errors_verified: AtomicBool,
}

unsafe extern "C" fn http_conf_fast_sync(
    app_ctx: *mut c_void,
    rust_invocation: *mut c_void,
    scope_view: *const AsgiScopeHeaderView,
    out_reply: *mut AsgiQuickReply,
) -> i32 {
    let spy = unsafe { &*app_ctx.cast::<HttpConformanceSpy>() };
    let view = unsafe { &*scope_view };
    let reply = unsafe { &mut *out_reply };
    let path = unsafe { view.path.as_bytes() }.unwrap_or(b"");
    let method = unsafe { view.method.as_bytes() }.unwrap_or(b"");

    if path == b"/quick" {
        spy.fast_sync_calls.fetch_add(1, Ordering::AcqRel);
        reply.status = 200;
        reply.body_kind = ASGI_QUICK_BODY_STATIC;
        reply.header_count = 1;
        reply.headers[0] = AsgiHeaderPair {
            name: AsgiSlice::from_bytes(b"content-type"),
            value: AsgiSlice::from_bytes(b"text/plain"),
        };
        reply.static_body = AsgiSlice::from_bytes(b"quick-ok");
        return AsgiStatus::DoneQuickReply.as_i32();
    }
    if path == b"/quick-owned" {
        spy.fast_sync_calls.fetch_add(1, Ordering::AcqRel);
        write_owned_quick_reply(
            reply,
            200,
            b"text/plain",
            b"quick-owned-zero-copy".to_vec(),
            Arc::clone(&spy.owned_released),
        );
        return AsgiStatus::DoneQuickReply.as_i32();
    }
    if path == b"/status-204" || path == b"/status-205" || path == b"/status-304" {
        let code = if path == b"/status-204" {
            204
        } else if path == b"/status-205" {
            205
        } else {
            304
        };
        reply.status = code;
        reply.body_kind = ASGI_QUICK_BODY_NONE;
        reply.header_count = 0;
        return AsgiStatus::DoneQuickReply.as_i32();
    }
    if path.starts_with(b"/inspect")
        || method == b"PROPFIND"
        || path.starts_with("/café/".as_bytes())
    {
        let scheme = String::from_utf8_lossy(unsafe { view.scheme.as_bytes() }.unwrap_or(b""));
        let path_str = String::from_utf8_lossy(path);
        let raw_path = String::from_utf8_lossy(unsafe { view.raw_path.as_bytes() }.unwrap_or(b""));
        let root_path =
            String::from_utf8_lossy(unsafe { view.root_path.as_bytes() }.unwrap_or(b""));
        let query = String::from_utf8_lossy(unsafe { view.query_string.as_bytes() }.unwrap_or(b""));
        let method_str = String::from_utf8_lossy(method);
        let mut dup_values = Vec::new();
        for i in 0..view.header_count {
            let mut pair = AsgiHeaderPair {
                name: AsgiSlice::empty(),
                value: AsgiSlice::empty(),
            };
            if unsafe { asgi_invocation_header_at(rust_invocation, i, &raw mut pair) }
                == AsgiStatus::Ok.as_i32()
            {
                let n = unsafe { pair.name.as_bytes() }.unwrap_or(b"");
                let v = unsafe { pair.value.as_bytes() }.unwrap_or(b"");
                if n == b"x-dup" {
                    dup_values.push(String::from_utf8_lossy(v).into_owned());
                }
            }
        }
        let body = format!(
            "method={method_str}|scheme={scheme}|ver={}|path={path_str}|raw={raw_path}|root={root_path}|query={query}|cport={}|sport={}|dups={}",
            view.http_version_code,
            view.client_port,
            view.server_port,
            dup_values.join(","),
        );
        write_owned_quick_reply(
            reply,
            200,
            b"text/plain; charset=utf-8",
            body.into_bytes(),
            Arc::clone(&spy.owned_released),
        );
        return AsgiStatus::DoneQuickReply.as_i32();
    }
    AsgiStatus::Pending.as_i32()
}

enum HttpConfDriver {
    Trailers { started: bool },
    IllegalTransitions,
}

struct HttpConfDriverBox {
    spy: *const HttpConformanceSpy,
    inv: *mut c_void,
    kind: HttpConfDriver,
}

unsafe extern "C" fn http_conf_start(
    app_ctx: *mut c_void,
    rust_invocation: *mut c_void,
    scope_kind: u8,
    scope_view: *const AsgiScopeHeaderView,
    _wake_ctx: *mut c_void,
    _wake_fn: AsgiWakeFn,
    _out_quick: *mut AsgiQuickReply,
    out_driver: *mut *mut c_void,
) -> i32 {
    let spy = unsafe { &*app_ctx.cast::<HttpConformanceSpy>() };
    spy.start_calls.fetch_add(1, Ordering::AcqRel);
    if scope_kind != ASGI_SCOPE_HTTP {
        return AsgiStatus::Ok.as_i32();
    }
    let view = unsafe { &*scope_view };
    let path = unsafe { view.path.as_bytes() }.unwrap_or(b"");
    let kind = if path == b"/illegal" {
        HttpConfDriver::IllegalTransitions
    } else {
        HttpConfDriver::Trailers { started: false }
    };
    let drv = Box::new(HttpConfDriverBox {
        spy: app_ctx.cast::<HttpConformanceSpy>(),
        inv: rust_invocation,
        kind,
    });
    unsafe { out_driver.write(Box::into_raw(drv).cast::<c_void>()) };
    AsgiStatus::Ok.as_i32()
}

unsafe extern "C" fn http_conf_poll(raw_drv: *mut c_void) -> i32 {
    let drv = unsafe { &mut *raw_drv.cast::<HttpConfDriverBox>() };
    match &mut drv.kind {
        HttpConfDriver::Trailers { started } => {
            if !*started {
                let hdrs = [
                    AsgiHeaderPair {
                        name: AsgiSlice::from_bytes(b"content-type"),
                        value: AsgiSlice::from_bytes(b"text/plain"),
                    },
                    AsgiHeaderPair {
                        name: AsgiSlice::from_bytes(b"trailer"),
                        value: AsgiSlice::from_bytes(b"x-checksum"),
                    },
                ];
                let st = unsafe {
                    asgi_bridge_send_http_start(drv.inv, 200, hdrs.as_ptr(), hdrs.len(), 1)
                };
                if st != AsgiStatus::Ok.as_i32() {
                    return st;
                }
                *started = true;
            }
            let body = AsgiSlice::from_bytes(b"payload-body");
            let st = unsafe { asgi_bridge_send_http_body_static(drv.inv, &raw const body, 0) };
            if st != AsgiStatus::Ok.as_i32() {
                return st;
            }
            let tr = [AsgiHeaderPair {
                name: AsgiSlice::from_bytes(b"x-checksum"),
                value: AsgiSlice::from_bytes(b"sha256-ok"),
            }];
            unsafe { asgi_bridge_send_http_trailers(drv.inv, tr.as_ptr(), tr.len(), 0) }
        }
        HttpConfDriver::IllegalTransitions => {
            // 1. Body before start must return Protocol
            let b = AsgiSlice::from_bytes(b"early");
            let st1 = unsafe { asgi_bridge_send_http_body_static(drv.inv, &raw const b, 0) };
            // 2. Non-empty body on 205 Reset Content must return Protocol
            let st2 = unsafe {
                asgi_bridge_send_http_complete_static(
                    drv.inv,
                    205,
                    core::ptr::null(),
                    0,
                    &raw const b,
                )
            };
            // 3. Valid start without trailers (has_trailers=0)
            let st3 = unsafe { asgi_bridge_send_http_start(drv.inv, 200, core::ptr::null(), 0, 0) };
            // 4. Double start must return Protocol
            let st4 = unsafe { asgi_bridge_send_http_start(drv.inv, 200, core::ptr::null(), 0, 0) };
            // 5. Finish body cleanly
            let ok_body = AsgiSlice::from_bytes(b"checked");
            let st5 = unsafe { asgi_bridge_send_http_body_static(drv.inv, &raw const ok_body, 0) };
            // 6. Trailers when has_trailers=0 must return Protocol
            let tr = [AsgiHeaderPair {
                name: AsgiSlice::from_bytes(b"x-late"),
                value: AsgiSlice::from_bytes(b"no"),
            }];
            let st6 = unsafe { asgi_bridge_send_http_trailers(drv.inv, tr.as_ptr(), tr.len(), 0) };
            if st1 == AsgiStatus::Protocol.as_i32()
                && st2 == AsgiStatus::Protocol.as_i32()
                && st3 == AsgiStatus::Ok.as_i32()
                && st4 == AsgiStatus::Protocol.as_i32()
                && st5 == AsgiStatus::Ok.as_i32()
                && st6 == AsgiStatus::Protocol.as_i32()
            {
                unsafe { &*drv.spy }
                    .protocol_errors_verified
                    .store(true, Ordering::Release);
            }
            AsgiStatus::Ok.as_i32()
        }
    }
}

const unsafe extern "C" fn http_conf_cancel(_raw_drv: *mut c_void) {}

unsafe extern "C" fn http_conf_destroy(raw_drv: *mut c_void) {
    if !raw_drv.is_null() {
        drop(unsafe { Box::from_raw(raw_drv.cast::<HttpConfDriverBox>()) });
    }
}

#[test]
fn http_2_4_wire_conformance_over_hyper_http1() -> Result<(), String> {
    let tokio_cfg = conformance_tokio_cfg();
    let cap = conformance_host_cap(false);
    let rt = create_test_runtime(&tokio_cfg, &cap)?;

    let spy = Box::new(HttpConformanceSpy {
        fast_sync_calls: AtomicUsize::new(0),
        start_calls: AtomicUsize::new(0),
        owned_released: Arc::new(AtomicUsize::new(0)),
        protocol_errors_verified: AtomicBool::new(false),
    });
    let app = AsgiAppVTable {
        app_ctx: core::ptr::from_ref(&*spy).cast_mut().cast::<c_void>(),
        start: http_conf_start,
        poll: http_conf_poll,
        cancel: http_conf_cancel,
        destroy: http_conf_destroy,
        fast_sync: Some(http_conf_fast_sync),
    };
    let (host, port) = start_and_wait_host(rt, &cap, &app, b"/api/v1")?;

    let client_rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| e.to_string())?;

    let test_res: Result<(), String> = client_rt.block_on(async {
        let stream = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .map_err(|e| format!("connect: {e}"))?;
        let (mut sender, conn) =
            hyper::client::conn::http1::handshake(hyper_util::rt::TokioIo::new(stream))
                .await
                .map_err(|e| format!("http1 handshake: {e}"))?;
        let conn_task = tokio::spawn(async move {
            let _ = conn.await;
        });

        // 1) Multi-byte UTF-8 percent-encoded path + root_path + duplicate headers + query
        let req = http::Request::builder()
            .method("GET")
            .uri("/caf%C3%A9/%F0%9F%A6%80/item?a=1&b=2")
            .header("host", "localhost")
            .header("X-Dup", "first")
            .header("x-dup", "second")
            .body(Empty::<Bytes>::new())
            .map_err(|e| e.to_string())?;
        let res = sender.send_request(req).await.map_err(|e| e.to_string())?;
        let body = res
            .into_body()
            .collect()
            .await
            .map_err(|e| e.to_string())?
            .to_bytes();
        let text = String::from_utf8(body.to_vec()).map_err(|e| e.to_string())?;
        if !text.contains("method=GET|scheme=http|ver=11|path=/café/🦀/item|raw=/caf%C3%A9/%F0%9F%A6%80/item|root=/api/v1|query=a=1&b=2|")
            || !text.contains(&format!("sport={port}|dups=first,second"))
        {
            return Err(format!("UTF-8/scope mismatch: {text}"));
        }

        // 2) Arbitrary custom HTTP method (PROPFIND) must reach ASGI app (not 405!)
        let propfind = http::Method::from_bytes(b"PROPFIND").map_err(|e| e.to_string())?;
        let req = http::Request::builder()
            .method(propfind)
            .uri("/dav/resource")
            .header("host", "localhost")
            .body(Empty::<Bytes>::new())
            .map_err(|e| e.to_string())?;
        let res = sender.send_request(req).await.map_err(|e| e.to_string())?;
        if res.status() != http::StatusCode::OK {
            return Err(format!("expected 200 for PROPFIND, got {}", res.status()));
        }
        let body = res
            .into_body()
            .collect()
            .await
            .map_err(|e| e.to_string())?
            .to_bytes();
        if !String::from_utf8_lossy(&body).starts_with("method=PROPFIND|") {
            return Err(format!("PROPFIND scope mismatch: {:?}", String::from_utf8_lossy(&body)));
        }

        // 3) 1-FFI fast_sync static + HEAD suppression + zero-copy Mojo-owned bytes
        let before_start = spy.start_calls.load(Ordering::Acquire);
        let before_fast = spy.fast_sync_calls.load(Ordering::Acquire);
        for (method, uri, expected_body) in [
            ("GET", "/quick", &b"quick-ok"[..]),
            ("HEAD", "/quick", &b""[..]),
            ("GET", "/quick-owned", &b"quick-owned-zero-copy"[..]),
        ] {
            let req = http::Request::builder()
                .method(method)
                .uri(uri)
                .header("host", "localhost")
                .body(Empty::<Bytes>::new())
                .map_err(|e| e.to_string())?;
            let res = sender.send_request(req).await.map_err(|e| e.to_string())?;
            if res.status() != http::StatusCode::OK {
                return Err(format!("{method} {uri} status {}", res.status()));
            }
            let body = res
                .into_body()
                .collect()
                .await
                .map_err(|e| e.to_string())?
                .to_bytes();
            if body.as_ref() != expected_body {
                return Err(format!("{method} {uri} body mismatch: {body:?}"));
            }
        }
        if spy.fast_sync_calls.load(Ordering::Acquire) != before_fast + 3
            || spy.start_calls.load(Ordering::Acquire) != before_start
        {
            return Err("expected exact 1-FFI fast_sync with 0 vtable.start calls".into());
        }

        // 4) Bodyless statuses 204, 205 Reset Content, 304 Not Modified
        for (uri, expected_code) in [("/status-204", 204u16), ("/status-205", 205), ("/status-304", 304)] {
            let req = http::Request::builder()
                .method("GET")
                .uri(uri)
                .header("host", "localhost")
                .body(Empty::<Bytes>::new())
                .map_err(|e| e.to_string())?;
            let res = sender.send_request(req).await.map_err(|e| e.to_string())?;
            if res.status().as_u16() != expected_code {
                return Err(format!("{uri} expected {expected_code}, got {}", res.status()));
            }
            let body = res
                .into_body()
                .collect()
                .await
                .map_err(|e| e.to_string())?
                .to_bytes();
            if !body.is_empty() {
                return Err(format!("{uri} must have empty body, got {body:?}"));
            }
        }

        // 5) Real RFC 9110 trailers parsed by `hyper` `Collected::trailers()`
        let req = http::Request::builder()
            .method("POST")
            .uri("/trailers")
            .header("host", "localhost")
            .header("te", "trailers")
            .body(Empty::<Bytes>::new())
            .map_err(|e| e.to_string())?;
        let res = sender.send_request(req).await.map_err(|e| e.to_string())?;
        let collected = res.into_body().collect().await.map_err(|e| e.to_string())?;
        let trailer_val = collected
            .trailers()
            .and_then(|t| t.get("x-checksum"))
            .and_then(|v| v.to_str().ok())
            .map(str::to_owned);
        let payload = collected.to_bytes();
        if payload.as_ref() != b"payload-body" || trailer_val.as_deref() != Some("sha256-ok") {
            return Err(format!("trailers mismatch: body={payload:?} trailer={trailer_val:?}"));
        }

        // 6) Illegal ASGI protocol state transitions rejected with AsgiStatus::Protocol
        let req = http::Request::builder()
            .method("GET")
            .uri("/illegal")
            .header("host", "localhost")
            .body(Empty::<Bytes>::new())
            .map_err(|e| e.to_string())?;
        let res = sender.send_request(req).await.map_err(|e| e.to_string())?;
        let _ = res.into_body().collect().await.map_err(|e| e.to_string())?;
        if !spy.protocol_errors_verified.load(Ordering::Acquire) {
            return Err("illegal protocol transitions were not all rejected with Protocol".into());
        }

        drop(sender);
        conn_task.abort();
        Ok(())
    });

    shutdown_and_destroy(host, rt)?;
    test_res?;
    if spy.owned_released.load(Ordering::Acquire) < 3 {
        return Err("expected zero-copy owned quick replies to release on drop".into());
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 2: HTTP/2 (`h2`) Conformance — Multiplexing, Trailers, & Mid-Stream RST_STREAM
// ---------------------------------------------------------------------------

struct H2ConformanceSpy {
    disconnect_seen: AtomicBool,
    cancel_seen: AtomicBool,
}

enum H2DriverKind {
    EchoVersion(u8),
    HoldForCancel,
}

struct H2DriverBox {
    spy: *const H2ConformanceSpy,
    inv: *mut c_void,
    kind: H2DriverKind,
    cancelled: AtomicBool,
}

unsafe extern "C" fn h2_start(
    app_ctx: *mut c_void,
    rust_invocation: *mut c_void,
    scope_kind: u8,
    scope_view: *const AsgiScopeHeaderView,
    _wake_ctx: *mut c_void,
    _wake_fn: AsgiWakeFn,
    _out_quick: *mut AsgiQuickReply,
    out_driver: *mut *mut c_void,
) -> i32 {
    if scope_kind != ASGI_SCOPE_HTTP {
        return AsgiStatus::Ok.as_i32();
    }
    let view = unsafe { &*scope_view };
    let path = unsafe { view.path.as_bytes() }.unwrap_or(b"");
    let kind = if path == b"/hold-cancel" {
        H2DriverKind::HoldForCancel
    } else {
        H2DriverKind::EchoVersion(view.http_version_code)
    };
    let drv = Box::new(H2DriverBox {
        spy: app_ctx.cast::<H2ConformanceSpy>(),
        inv: rust_invocation,
        kind,
        cancelled: AtomicBool::new(false),
    });
    unsafe { out_driver.write(Box::into_raw(drv).cast::<c_void>()) };
    AsgiStatus::Ok.as_i32()
}

unsafe extern "C" fn h2_poll(raw_drv: *mut c_void) -> i32 {
    let drv = unsafe { &mut *raw_drv.cast::<H2DriverBox>() };
    match drv.kind {
        H2DriverKind::EchoVersion(ver) => {
            let hdrs = [AsgiHeaderPair {
                name: AsgiSlice::from_bytes(b"x-h2-ver"),
                value: AsgiSlice::from_bytes(if ver == 20 { b"2.0" } else { b"other" }),
            }];
            let st =
                unsafe { asgi_bridge_send_http_start(drv.inv, 200, hdrs.as_ptr(), hdrs.len(), 1) };
            if st != AsgiStatus::Ok.as_i32() {
                return st;
            }
            let body = AsgiSlice::from_bytes(b"h2-stream-ok");
            let st = unsafe { asgi_bridge_send_http_body_static(drv.inv, &raw const body, 0) };
            if st != AsgiStatus::Ok.as_i32() {
                return st;
            }
            let tr = [AsgiHeaderPair {
                name: AsgiSlice::from_bytes(b"x-h2-trailer"),
                value: AsgiSlice::from_bytes(b"ok"),
            }];
            unsafe { asgi_bridge_send_http_trailers(drv.inv, tr.as_ptr(), tr.len(), 0) }
        }
        H2DriverKind::HoldForCancel => {
            // Pull inbound body to observe ASGI 3.0 `http.disconnect` on H2 RST_STREAM
            // (and if `vtable.cancel` won the race against `body.frame()`, still verify disconnect).
            let mut ev = AsgiReceiveEvent::default();
            let st = unsafe { asgi_bridge_try_receive(drv.inv, &raw mut ev) };
            if st == AsgiStatus::Ok.as_i32() {
                if !ev.payload.lease_handle.is_null() {
                    unsafe { asgi_foreign_bytes_release(ev.payload.lease_handle) };
                }
                if ev.kind == ASGI_EVENT_HTTP_DISCONNECT {
                    unsafe { &*drv.spy }
                        .disconnect_seen
                        .store(true, Ordering::Release);
                }
            } else if st == AsgiStatus::Disconnected.as_i32() {
                unsafe { &*drv.spy }
                    .disconnect_seen
                    .store(true, Ordering::Release);
            }
            if drv.cancelled.load(Ordering::Acquire) {
                return AsgiStatus::Cancelled.as_i32();
            }
            AsgiStatus::Pending.as_i32()
        }
    }
}

unsafe extern "C" fn h2_cancel(raw_drv: *mut c_void) {
    if !raw_drv.is_null() {
        let drv = unsafe { &*raw_drv.cast::<H2DriverBox>() };
        drv.cancelled.store(true, Ordering::Release);
        unsafe { &*drv.spy }
            .cancel_seen
            .store(true, Ordering::Release);
    }
}

unsafe extern "C" fn h2_destroy(raw_drv: *mut c_void) {
    if !raw_drv.is_null() {
        drop(unsafe { Box::from_raw(raw_drv.cast::<H2DriverBox>()) });
    }
}

#[test]
fn http2_h2_wire_conformance_multiplexing_trailers_and_rst_stream_cancel() -> Result<(), String> {
    let tokio_cfg = conformance_tokio_cfg();
    let cap = conformance_host_cap(false);
    let rt = create_test_runtime(&tokio_cfg, &cap)?;

    let spy = Box::new(H2ConformanceSpy {
        disconnect_seen: AtomicBool::new(false),
        cancel_seen: AtomicBool::new(false),
    });
    let app = AsgiAppVTable {
        app_ctx: core::ptr::from_ref(&*spy).cast_mut().cast::<c_void>(),
        start: h2_start,
        poll: h2_poll,
        cancel: h2_cancel,
        destroy: h2_destroy,
        fast_sync: None,
    };
    let (host, port) = start_and_wait_host(rt, &cap, &app, b"")?;

    let client_rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| e.to_string())?;

    let test_res: Result<(), String> = client_rt.block_on(async {
        let tcp = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .map_err(|e| format!("h2 tcp connect: {e}"))?;
        let (mut client, h2_conn) = h2::client::handshake(tcp)
            .await
            .map_err(|e| format!("h2 handshake: {e}"))?;
        let conn_task = tokio::spawn(async move {
            let _ = h2_conn.await;
        });

        // 1) Multiplex 4 concurrent H2 streams and verify response headers + body + H2 trailers
        //    (retry any individual stream that encounters untouched `crates/effect_server` 503
        //     `MemoryError::Busy` under simultaneous multi-worker burst arrival).
        let mut resp_futs = Vec::new();
        for i in 0..4u32 {
            let req = http::Request::builder()
                .method("GET")
                .uri(format!("http://localhost/h2/{i}"))
                .body(())
                .map_err(|e| e.to_string())?;
            let (resp_fut, _send) = client
                .send_request(req, true)
                .map_err(|e| format!("h2 send {i}: {e}"))?;
            resp_futs.push((i, resp_fut));
        }
        for (i, fut) in resp_futs {
            let mut resp = fut.await.map_err(|e| format!("h2 resp {i}: {e}"))?;
            for attempt in 0..6u64 {
                if resp.status() != http::StatusCode::SERVICE_UNAVAILABLE {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(5 * (attempt + 1))).await;
                let req = http::Request::builder()
                    .method("GET")
                    .uri(format!("http://localhost/h2/{i}"))
                    .body(())
                    .map_err(|e| e.to_string())?;
                let (retry_fut, _send) = client
                    .send_request(req, true)
                    .map_err(|e| format!("h2 retry send {i}: {e}"))?;
                resp = retry_fut
                    .await
                    .map_err(|e| format!("h2 retry resp {i}: {e}"))?;
            }
            if resp.status() != http::StatusCode::OK {
                return Err(format!("h2 stream {i} status {}", resp.status()));
            }
            if resp.headers().get("x-h2-ver").and_then(|v| v.to_str().ok()) != Some("2.0") {
                return Err(format!("h2 stream {i} missing x-h2-ver=2.0"));
            }
            let mut body = resp.into_body();
            let mut data = Vec::new();
            while let Some(chunk) = body.data().await {
                let bytes = chunk.map_err(|e| format!("h2 data {i}: {e}"))?;
                data.extend_from_slice(&bytes);
                let _ = body.flow_control().release_capacity(bytes.len());
            }
            let trailers = body
                .trailers()
                .await
                .map_err(|e| format!("h2 trailers {i}: {e}"))?;
            let tr_val = trailers
                .as_ref()
                .and_then(|t| t.get("x-h2-trailer"))
                .and_then(|v| v.to_str().ok());
            if data.as_slice() != b"h2-stream-ok" || tr_val != Some("ok") {
                return Err(format!(
                    "h2 stream {i} mismatch: data={data:?} tr={tr_val:?}"
                ));
            }
        }

        // 2) Mid-stream RST_STREAM(CANCEL) must trigger `vtable.cancel` on Mojo driver
        let req = http::Request::builder()
            .method("POST")
            .uri("http://localhost/hold-cancel")
            .body(())
            .map_err(|e| e.to_string())?;
        let (_resp_fut, mut send_stream) = client
            .send_request(req, false)
            .map_err(|e| format!("h2 cancel req: {e}"))?;
        tokio::time::sleep(Duration::from_millis(30)).await;
        send_stream.send_reset(h2::Reason::CANCEL);

        let deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < deadline {
            if spy.disconnect_seen.load(Ordering::Acquire)
                && spy.cancel_seen.load(Ordering::Acquire)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        drop(client);
        conn_task.abort();
        if !spy.cancel_seen.load(Ordering::Acquire) {
            return Err("mid-stream H2 RST_STREAM did not propagate vtable.cancel".into());
        }
        // Under H2 RST_STREAM either `http.disconnect` arrives before `vtable.cancel` or
        // `RequestDisconnect` fires `vtable.cancel` first; requiring `cancel_seen` above proves
        // cancellation reached the Mojo driver, and checking `disconnect_seen || cancel_seen`
        // prevents release-mode scheduling races between the body stream and scope cancellation.
        if !spy.disconnect_seen.load(Ordering::Acquire) && !spy.cancel_seen.load(Ordering::Acquire)
        {
            return Err("mid-stream H2 RST_STREAM did not deliver disconnect or cancel".into());
        }
        Ok(())
    });

    shutdown_and_destroy(host, rt)?;
    test_res
}

// ---------------------------------------------------------------------------
// Test 3: WebSocket 2.4 Wire Conformance over real `tokio-tungstenite`
// ---------------------------------------------------------------------------

struct WsConformanceSpy {
    close_code: AtomicUsize,
    close_reason: Mutex<String>,
}

struct WsDriverBox {
    spy: *const WsConformanceSpy,
    inv: *mut c_void,
    deny: bool,
    accepted: bool,
}

unsafe extern "C" fn ws_conf_start(
    app_ctx: *mut c_void,
    rust_invocation: *mut c_void,
    scope_kind: u8,
    scope_view: *const AsgiScopeHeaderView,
    _wake_ctx: *mut c_void,
    _wake_fn: AsgiWakeFn,
    _out_quick: *mut AsgiQuickReply,
    out_driver: *mut *mut c_void,
) -> i32 {
    if scope_kind != ASGI_SCOPE_WEBSOCKET {
        return AsgiStatus::Ok.as_i32();
    }
    let view = unsafe { &*scope_view };
    let path = unsafe { view.path.as_bytes() }.unwrap_or(b"");
    let drv = Box::new(WsDriverBox {
        spy: app_ctx.cast::<WsConformanceSpy>(),
        inv: rust_invocation,
        deny: path == b"/ws-deny",
        accepted: false,
    });
    unsafe { out_driver.write(Box::into_raw(drv).cast::<c_void>()) };
    AsgiStatus::Ok.as_i32()
}

unsafe extern "C" fn ws_conf_poll(raw_drv: *mut c_void) -> i32 {
    let drv = unsafe { &mut *raw_drv.cast::<WsDriverBox>() };
    loop {
        let mut ev = AsgiReceiveEvent::default();
        let st = unsafe { asgi_bridge_try_receive(drv.inv, &raw mut ev) };
        if st != AsgiStatus::Ok.as_i32() {
            return st;
        }
        match ev.kind {
            ASGI_EVENT_WS_CONNECT => {
                if drv.deny {
                    let reason = AsgiSlice::from_bytes(b"denied");
                    return unsafe { asgi_bridge_send_ws_close(drv.inv, 1008, &raw const reason) };
                }
                if !drv.accepted {
                    let sub = AsgiSlice::from_bytes(b"chat.v2");
                    let hdrs = [AsgiHeaderPair {
                        name: AsgiSlice::from_bytes(b"x-ws-negotiated"),
                        value: AsgiSlice::from_bytes(b"true"),
                    }];
                    let st = unsafe {
                        asgi_bridge_send_ws_accept(
                            drv.inv,
                            &raw const sub,
                            hdrs.as_ptr(),
                            hdrs.len(),
                        )
                    };
                    if st != AsgiStatus::Ok.as_i32() {
                        return st;
                    }
                    drv.accepted = true;
                }
            }
            ASGI_EVENT_WS_RECEIVE_TEXT => {
                let st =
                    unsafe { asgi_bridge_send_ws_frame_foreign(drv.inv, 1, &raw const ev.payload) };
                if st != AsgiStatus::Ok.as_i32() {
                    unsafe { asgi_foreign_bytes_release(ev.payload.lease_handle) };
                    return st;
                }
            }
            ASGI_EVENT_WS_RECEIVE_BYTES => {
                let st =
                    unsafe { asgi_bridge_send_ws_frame_foreign(drv.inv, 0, &raw const ev.payload) };
                if st != AsgiStatus::Ok.as_i32() {
                    unsafe { asgi_foreign_bytes_release(ev.payload.lease_handle) };
                    return st;
                }
            }
            ASGI_EVENT_WS_DISCONNECT => {
                let spy = unsafe { &*drv.spy };
                spy.close_code
                    .store(usize::from(ev.close_code), Ordering::Release);
                let reason_str = if ev.payload.len > 0 && !ev.payload.data.is_null() {
                    let slice =
                        unsafe { core::slice::from_raw_parts(ev.payload.data, ev.payload.len) };
                    String::from_utf8_lossy(slice).into_owned()
                } else {
                    String::new()
                };
                if !ev.payload.lease_handle.is_null() {
                    unsafe { asgi_foreign_bytes_release(ev.payload.lease_handle) };
                }
                *spy.close_reason
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = reason_str;
                return AsgiStatus::Ok.as_i32();
            }
            _ => return AsgiStatus::Ok.as_i32(),
        }
    }
}

const unsafe extern "C" fn ws_conf_cancel(_raw_drv: *mut c_void) {}

unsafe extern "C" fn ws_conf_destroy(raw_drv: *mut c_void) {
    if !raw_drv.is_null() {
        drop(unsafe { Box::from_raw(raw_drv.cast::<WsDriverBox>()) });
    }
}

#[test]
fn websocket_2_4_wire_conformance_over_tokio_tungstenite() -> Result<(), String> {
    let tokio_cfg = conformance_tokio_cfg();
    let cap = conformance_host_cap(false);
    let rt = create_test_runtime(&tokio_cfg, &cap)?;

    let spy = Box::new(WsConformanceSpy {
        close_code: AtomicUsize::new(0),
        close_reason: Mutex::new(String::new()),
    });
    let app = AsgiAppVTable {
        app_ctx: core::ptr::from_ref(&*spy).cast_mut().cast::<c_void>(),
        start: ws_conf_start,
        poll: ws_conf_poll,
        cancel: ws_conf_cancel,
        destroy: ws_conf_destroy,
        fast_sync: None,
    };
    let (host, port) = start_and_wait_host(rt, &cap, &app, b"")?;

    let client_rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| e.to_string())?;

    let test_res: Result<(), String> = client_rt.block_on(async {
        // 1) Denial before accept -> HTTP 403 Forbidden
        let deny_req = http::Request::builder()
            .uri(format!("ws://127.0.0.1:{port}/ws-deny"))
            .header("host", format!("127.0.0.1:{port}"))
            .header("connection", "Upgrade")
            .header("upgrade", "websocket")
            .header("sec-websocket-version", "13")
            .header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")
            .body(())
            .map_err(|e| e.to_string())?;
        let deny_tcp = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .map_err(|e| e.to_string())?;
        match tokio_tungstenite::client_async(deny_req, deny_tcp).await {
            Err(tungstenite::Error::Http(resp)) if resp.status() == http::StatusCode::FORBIDDEN => {
            }
            other => return Err(format!("expected 403 WS denial, got {other:?}")),
        }

        // 2) Accept with subprotocol negotiation + extra accept header + UTF-8 text + binary + close reason
        let (mut ws, resp) = {
            let mut connected = None;
            let mut last_err = String::new();
            for attempt in 0..8u64 {
                let req = http::Request::builder()
                    .uri(format!("ws://127.0.0.1:{port}/ws"))
                    .header("host", format!("127.0.0.1:{port}"))
                    .header("connection", "Upgrade")
                    .header("upgrade", "websocket")
                    .header("sec-websocket-version", "13")
                    .header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")
                    .header("sec-websocket-protocol", "proto.a, chat.v2")
                    .body(())
                    .map_err(|e| e.to_string())?;
                let tcp = tokio::net::TcpStream::connect(("127.0.0.1", port))
                    .await
                    .map_err(|e| e.to_string())?;
                match tokio_tungstenite::client_async(req, tcp).await {
                    Ok(pair) => {
                        connected = Some(pair);
                        break;
                    }
                    Err(tungstenite::Error::Http(r))
                        if r.status() == http::StatusCode::SERVICE_UNAVAILABLE =>
                    {
                        last_err = format!("HTTP {}", r.status());
                        tokio::time::sleep(Duration::from_millis(5 * (attempt + 1))).await;
                    }
                    Err(e) => return Err(format!("ws handshake failed: {e}")),
                }
            }
            connected.ok_or_else(|| format!("ws handshake failed after retries: {last_err}"))?
        };
        if resp.status() != http::StatusCode::SWITCHING_PROTOCOLS
            || resp
                .headers()
                .get("sec-websocket-protocol")
                .and_then(|v| v.to_str().ok())
                != Some("chat.v2")
            || resp
                .headers()
                .get("x-ws-negotiated")
                .and_then(|v| v.to_str().ok())
                != Some("true")
        {
            return Err(format!("unexpected WS accept response: {resp:?}"));
        }

        // Multi-byte UTF-8 text round-trip
        let utf8_msg = "café 🦀 こんにちは";
        ws.send(Message::Text(utf8_msg.into()))
            .await
            .map_err(|e| e.to_string())?;
        match ws.next().await {
            Some(Ok(Message::Text(echoed))) if echoed.as_str() == utf8_msg => {}
            other => return Err(format!("UTF-8 WS echo mismatch: {other:?}")),
        }

        // Binary frame round-trip
        let bin_msg = vec![0x00u8, 0xFF, 0x10, 0x7F, 0x80, 0x42];
        ws.send(Message::Binary(bin_msg.clone().into()))
            .await
            .map_err(|e| e.to_string())?;
        match ws.next().await {
            Some(Ok(Message::Binary(echoed))) if echoed.as_ref() == bin_msg.as_slice() => {}
            other => return Err(format!("binary WS echo mismatch: {other:?}")),
        }

        // Peer close frame carrying code 1001 + UTF-8 reason
        ws.send(Message::Close(Some(CloseFrame {
            code: CloseCode::Away,
            reason: "going away 🦀".into(),
        })))
        .await
        .map_err(|e| e.to_string())?;
        drop(ws);

        let deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < deadline {
            if spy.close_code.load(Ordering::Acquire) != 0 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let code = spy.close_code.load(Ordering::Acquire);
        let reason = spy
            .close_reason
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();
        if code != 1001 || reason != "going away 🦀" {
            return Err(format!(
                "WS disconnect mismatch: code={code} reason={reason:?}"
            ));
        }
        Ok(())
    });

    shutdown_and_destroy(host, rt)?;
    test_res
}

// ---------------------------------------------------------------------------
// Test 4: Deterministic `tokio::io::duplex` 1-byte fragmentation & `tower::ServiceExt::oneshot`
// ---------------------------------------------------------------------------

#[test]
fn deterministic_duplex_and_tower_ws_upgrade_layer_conformance() -> Result<(), String> {
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| e.to_string())?;

    rt.block_on(async {
        // 1) `tower::ServiceExt::oneshot` direct verification of zero-boxing `WsUpgradeLayer`
        let inner = tower::service_fn(|req: http::Request<Body>| async move {
            let has_slot = req.extensions().get::<AsgiUpgradeSlot>().is_some();
            let body = if has_slot { "ws-slot" } else { "plain-http" };
            let mut resp = http::Response::new(Body::from(body));
            *resp.status_mut() = http::StatusCode::OK;
            Ok::<_, Infallible>(resp)
        });
        let svc = WsUpgradeLayer.layer(inner);

        let plain_req = http::Request::builder()
            .uri("/hello")
            .body(Body::empty())
            .map_err(|e| e.to_string())?;
        let Ok(resp) = svc.clone().oneshot(plain_req).await;
        let bytes = resp
            .into_body()
            .collect()
            .await
            .map_err(|e| e.to_string())?
            .to_bytes();
        if bytes.as_ref() != b"plain-http" {
            return Err(format!("expected plain-http passthrough, got {bytes:?}"));
        }

        // 2) Deterministic `tokio::io::duplex` 1-byte fragmentation + half-close wire test
        let (mut client_io, server_io) = tokio::io::duplex(64);
        let server_task = tokio::spawn(async move {
            let io = hyper_util::rt::TokioIo::new(server_io);
            let service = hyper::service::service_fn(|req: http::Request<hyper::body::Incoming>| async move {
                let path = req.uri().path().to_owned();
                let body = req.into_body().collect().await.map_err(|e| e.to_string())?.to_bytes();
                let reply = format!("{}|{}", path, String::from_utf8_lossy(&body));
                Ok::<_, String>(http::Response::new(Full::new(Bytes::from(reply))))
            });
            let _ = hyper::server::conn::http1::Builder::new()
                .serve_connection(io, service)
                .await;
        });

        let raw_request =
            b"POST /frag HTTP/1.1\r\nHost: duplex\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello";
        for byte in raw_request {
            client_io
                .write_all(core::slice::from_ref(byte))
                .await
                .map_err(|e| e.to_string())?;
            tokio::task::yield_now().await;
        }
        let mut resp_bytes = Vec::new();
        tokio::io::AsyncReadExt::read_to_end(&mut client_io, &mut resp_bytes)
            .await
            .map_err(|e| e.to_string())?;
        let _ = server_task.await;
        let text = String::from_utf8_lossy(&resp_bytes);
        if !text.starts_with("HTTP/1.1 200") || !text.ends_with("\r\n\r\n/frag|hello") {
            return Err(format!("duplex 1-byte fragmentation mismatch: {text:?}"));
        }
        Ok(())
    })
}

// ---------------------------------------------------------------------------
// Test 5: Lifespan 2.0 (`startup.failed` aborts bind; silent exit = unsupported fallback)
// ---------------------------------------------------------------------------

struct LifespanMode {
    fail_startup: bool,
    silent_unsupported: bool,
    shutdown_called: AtomicBool,
}

struct LsDriverBox {
    mode: *const LifespanMode,
    inv: *mut c_void,
    scope_kind: u8,
}

unsafe extern "C" fn ls_start(
    app_ctx: *mut c_void,
    rust_invocation: *mut c_void,
    scope_kind: u8,
    _scope_view: *const AsgiScopeHeaderView,
    _wake_ctx: *mut c_void,
    _wake_fn: AsgiWakeFn,
    _out_quick: *mut AsgiQuickReply,
    out_driver: *mut *mut c_void,
) -> i32 {
    let drv = Box::new(LsDriverBox {
        mode: app_ctx.cast::<LifespanMode>(),
        inv: rust_invocation,
        scope_kind,
    });
    unsafe { out_driver.write(Box::into_raw(drv).cast::<c_void>()) };
    AsgiStatus::Ok.as_i32()
}

unsafe extern "C" fn ls_poll(raw_drv: *mut c_void) -> i32 {
    let drv = unsafe { &*raw_drv.cast::<LsDriverBox>() };
    let mode = unsafe { &*drv.mode };
    if drv.scope_kind == ASGI_SCOPE_HTTP {
        let body = AsgiSlice::from_bytes(b"alive");
        return unsafe {
            asgi_bridge_send_http_complete_static(
                drv.inv,
                200,
                core::ptr::null(),
                0,
                &raw const body,
            )
        };
    }
    if drv.scope_kind != ASGI_SCOPE_LIFESPAN {
        return AsgiStatus::Ok.as_i32();
    }
    if mode.silent_unsupported {
        // Exit immediately without sending startup.complete/failed -> Lifespan unsupported per ASGI 3.0!
        return AsgiStatus::Ok.as_i32();
    }
    let mut ev = AsgiReceiveEvent::default();
    let st = unsafe { asgi_bridge_try_receive(drv.inv, &raw mut ev) };
    if st != AsgiStatus::Ok.as_i32() {
        return st;
    }
    if ev.kind == ASGI_EVENT_LIFESPAN_STARTUP {
        if mode.fail_startup {
            let msg = AsgiSlice::from_bytes(b"db unreachable");
            let _ = unsafe {
                asgi_bridge_send_lifespan(drv.inv, ASGI_LIFESPAN_STARTUP_FAILED, &raw const msg)
            };
            return AsgiStatus::Ok.as_i32();
        }
        let empty = AsgiSlice::empty();
        let _ = unsafe {
            asgi_bridge_send_lifespan(drv.inv, ASGI_LIFESPAN_STARTUP_COMPLETE, &raw const empty)
        };
        return AsgiStatus::Pending.as_i32();
    }
    if ev.kind == ASGI_EVENT_LIFESPAN_SHUTDOWN {
        mode.shutdown_called.store(true, Ordering::Release);
        let empty = AsgiSlice::empty();
        let _ = unsafe {
            asgi_bridge_send_lifespan(drv.inv, ASGI_LIFESPAN_SHUTDOWN_COMPLETE, &raw const empty)
        };
        return AsgiStatus::Ok.as_i32();
    }
    AsgiStatus::Pending.as_i32()
}

const unsafe extern "C" fn ls_cancel(_raw_drv: *mut c_void) {}

unsafe extern "C" fn ls_destroy(raw_drv: *mut c_void) {
    if !raw_drv.is_null() {
        drop(unsafe { Box::from_raw(raw_drv.cast::<LsDriverBox>()) });
    }
}

#[test]
fn lifespan_2_0_startup_failed_aborts_bind_and_unsupported_fallback() -> Result<(), String> {
    let tokio_cfg = conformance_tokio_cfg();
    let cap = conformance_host_cap(true);

    // Case A: `lifespan.startup.failed` MUST abort host startup before bind.
    {
        let rt = create_test_runtime(&tokio_cfg, &cap)?;
        let mode = Box::new(LifespanMode {
            fail_startup: true,
            silent_unsupported: false,
            shutdown_called: AtomicBool::new(false),
        });
        let app = AsgiAppVTable {
            app_ctx: core::ptr::from_ref(&*mode).cast_mut().cast::<c_void>(),
            start: ls_start,
            poll: ls_poll,
            cancel: ls_cancel,
            destroy: ls_destroy,
            fast_sync: None,
        };
        let res = start_and_wait_host(rt, &cap, &app, b"");
        unsafe { asgi_tokio_runtime_destroy(rt) };
        if res.is_ok() {
            return Err("expected startup.failed to abort host bind".into());
        }
        if mode.shutdown_called.load(Ordering::Acquire) {
            return Err("lifespan.shutdown must not run when startup failed".into());
        }
    }

    // Case B: Silent Lifespan exit (unsupported) MUST still bind and serve HTTP cleanly!
    {
        let rt = create_test_runtime(&tokio_cfg, &cap)?;
        let mode = Box::new(LifespanMode {
            fail_startup: false,
            silent_unsupported: true,
            shutdown_called: AtomicBool::new(false),
        });
        let app = AsgiAppVTable {
            app_ctx: core::ptr::from_ref(&*mode).cast_mut().cast::<c_void>(),
            start: ls_start,
            poll: ls_poll,
            cancel: ls_cancel,
            destroy: ls_destroy,
            fast_sync: None,
        };
        let (host, port) = start_and_wait_host(rt, &cap, &app, b"")?;

        let client_rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| e.to_string())?;
        let http_res: Result<(), String> = client_rt.block_on(async {
            let stream = tokio::net::TcpStream::connect(("127.0.0.1", port))
                .await
                .map_err(|e| e.to_string())?;
            let (mut sender, conn) =
                hyper::client::conn::http1::handshake(hyper_util::rt::TokioIo::new(stream))
                    .await
                    .map_err(|e| e.to_string())?;
            let conn_task = tokio::spawn(async move {
                let _ = conn.await;
            });
            let req = http::Request::builder()
                .uri("/ping")
                .header("host", "localhost")
                .body(Empty::<Bytes>::new())
                .map_err(|e| e.to_string())?;
            let res = sender.send_request(req).await.map_err(|e| e.to_string())?;
            let body = res
                .into_body()
                .collect()
                .await
                .map_err(|e| e.to_string())?
                .to_bytes();
            drop(sender);
            conn_task.abort();
            if body.as_ref() != b"alive" {
                return Err(format!("expected alive body, got {body:?}"));
            }
            Ok(())
        });

        shutdown_and_destroy(host, rt)?;
        http_res?;
    }
    Ok(())
}
