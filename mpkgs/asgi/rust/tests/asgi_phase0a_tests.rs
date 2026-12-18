#![allow(
    clippy::too_many_lines,
    clippy::items_after_statements,
    clippy::similar_names,
    clippy::struct_field_names
)]

//! Comprehensive Rust unit & live TCP integration tests for Phase 0A `asgi_server` capabilities:
//! - Typed reversible routing (`AsgiRouteTable`, `effect_server::Route` / `Router`, reverse URL
//!   RFC 3986 percent-encoding, `EXT_ASGI_ROUTE_MATCH`, `path_capture`, `404`, `405` + `Allow`,
//!   `HEAD`-to-`GET`)
//! - Lazy `Request` body claiming, `BodyClaimed` mutual exclusion, `FormPolicy::prepared_storage_bytes`,
//!   `decode_url_encoded_pairs`, strict `Field` extraction (Query/Header/Cookie), live `read_form`,
//!   accounted multipart fields, and streaming `MultipartReader` with mandatory unread-part draining
//! - RFC 9110 conditional validators (`ResourceValidators::{evaluate, write}`), RFC 9110 content
//!   negotiation (`select_representation_from_headers`, `media_parts`), validated `Set-Cookie`
//!   formatting (`ReplyCookie::{new, deletion}`), RFC 9457 JSON problems (`HttpProblem`,
//!   `ValidationProblem`), SSE framing + `Last-Event-ID` cursor + streaming `send_http_sse`,
//!   and RFC 9110 file range delivery (`200`, `206`, `416`, `If-Range`, `304`, `HEAD`).

use asgi_server::abi::{
    ASGI_COND_NOT_MODIFIED, ASGI_COND_PRECONDITION_FAILED, ASGI_COND_PROCEED,
    ASGI_EVENT_LIFESPAN_SHUTDOWN, ASGI_EVENT_LIFESPAN_STARTUP, ASGI_FIELD_FLAG,
    ASGI_FIELD_OPTIONAL, ASGI_FIELD_REQUIRED, ASGI_FIELD_SOURCE_COOKIE, ASGI_FIELD_SOURCE_HEADER,
    ASGI_FIELD_SOURCE_QUERY, ASGI_INPUT_ERR_NONE, ASGI_LIFESPAN_SHUTDOWN_COMPLETE,
    ASGI_LIFESPAN_STARTUP_COMPLETE, ASGI_METHOD_GET, ASGI_METHOD_POST, ASGI_ROUTE_SCALAR_STRING,
    ASGI_ROUTE_SCALAR_U64, ASGI_ROUTE_SCALAR_UUID, ASGI_ROUTE_SEG_CAPTURE,
    ASGI_ROUTE_SEG_CATCH_ALL, ASGI_ROUTE_SEG_DEFAULT_CAPTURE, ASGI_ROUTE_SEG_LITERAL,
    ASGI_ROUTE_SEG_OPTIONAL_CAPTURE, ASGI_ROUTE_SEG_SEGMENT, ASGI_SAMESITE_LAX,
    ASGI_SAMESITE_UNSET, ASGI_SCOPE_HTTP, ASGI_SCOPE_LIFESPAN, ASGI_TEXT_UNIT_BYTES,
    AsgiAllocatorVTable, AsgiAppVTable, AsgiBoundAddr, AsgiExtensionEntry, AsgiForeignBytes,
    AsgiHeaderPair, AsgiHostCapacities, AsgiMojoOwnedBytes, AsgiQuickReply, AsgiReceiveEvent,
    AsgiRustDemand, AsgiRustSegmentBudget, AsgiScopeHeaderView, AsgiSlice, AsgiStatus,
    AsgiTokioConfig, AsgiWakeFn, CAsgiAccountedMultipartPolicy, CAsgiCookieSpec,
    CAsgiFileRangeSpec, CAsgiFormPolicy, CAsgiMediaOffer, CAsgiMultipartPartInfo,
    CAsgiMultipartPolicy, CAsgiParamPair, CAsgiProblemSpec, CAsgiRouteSegment, CAsgiRouteSpec,
    CAsgiSsePolicy, CAsgiSseRecord, CAsgiValidationErrorEntry, CAsgiValidationProblemSpec,
    CAsgiValidators,
};
use asgi_server::demand::compute_rust_demand;
use asgi_server::extension_hooks::EXT_ASGI_ROUTE_MATCH;
use asgi_server::input_bridge::MultipartStreamHandle;
use asgi_server::{
    asgi_bridge_decode_url_encoded, asgi_bridge_encode_sse_record,
    asgi_bridge_evaluate_validators_raw, asgi_bridge_extract_field, asgi_bridge_format_cookie,
    asgi_bridge_multipart_close, asgi_bridge_multipart_next_part, asgi_bridge_multipart_open,
    asgi_bridge_multipart_poll_open, asgi_bridge_multipart_read_chunk,
    asgi_bridge_negotiate_accept_headers, asgi_bridge_read_accounted_multipart_fields,
    asgi_bridge_read_form, asgi_bridge_render_problem, asgi_bridge_render_validation_problem,
    asgi_bridge_send_file_range, asgi_bridge_send_http_complete_owned,
    asgi_bridge_send_http_complete_static, asgi_bridge_send_http_sse, asgi_bridge_send_http_start,
    asgi_bridge_send_lifespan, asgi_bridge_sse_cursor, asgi_bridge_try_receive,
    asgi_bridge_validate_media_type, asgi_extensions_destroy, asgi_extensions_new,
    asgi_extensions_set_route_table, asgi_foreign_bytes_release, asgi_form_prepared_storage_bytes,
    asgi_host_destroy, asgi_host_poll_ready, asgi_host_poll_shutdown, asgi_host_request_shutdown,
    asgi_host_start, asgi_invocation_extension_find, asgi_invocation_path_capture,
    asgi_route_build_path, asgi_route_table_add, asgi_route_table_count, asgi_route_table_destroy,
    asgi_route_table_new, asgi_tokio_runtime_create, asgi_tokio_runtime_destroy,
};
use std::alloc::{Layout, alloc, dealloc};
use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

// ---------------------------------------------------------------------------
// Simulated consumer Mojo `Region[RustServerSegment]` allocator & WaitSignal
// ---------------------------------------------------------------------------

struct FakeMojoSegment {
    budget: usize,
    active: AtomicUsize,
    dropped: Arc<AtomicBool>,
}

unsafe extern "C" fn fake_alloc(
    ctx: *mut c_void,
    size: usize,
    align: usize,
    out_err: *mut i32,
) -> *mut u8 {
    let seg = unsafe { &*ctx.cast::<FakeMojoSegment>() };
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

unsafe extern "C" fn fake_dealloc(ctx: *mut c_void, ptr: *mut u8, size: usize, align: usize) {
    let seg = unsafe { &*ctx.cast::<FakeMojoSegment>() };
    if let Ok(layout) = Layout::from_size_align(size, align) {
        unsafe { dealloc(ptr, layout) };
    }
    seg.active.fetch_sub(size, Ordering::AcqRel);
}

unsafe extern "C" fn fake_drop_ctx(ctx: *mut c_void) {
    if !ctx.is_null() {
        let seg = unsafe { Box::from_raw(ctx.cast::<FakeMojoSegment>()) };
        seg.dropped.store(true, Ordering::Release);
    }
}

fn make_segment_vtable(budget: usize) -> (AsgiAllocatorVTable, Arc<AtomicBool>) {
    let dropped = Arc::new(AtomicBool::new(false));
    let seg = Box::new(FakeMojoSegment {
        budget,
        active: AtomicUsize::new(0),
        dropped: Arc::clone(&dropped),
    });
    let vtable = AsgiAllocatorVTable {
        ctx: Box::into_raw(seg).cast::<c_void>(),
        allocate: fake_alloc,
        deallocate: fake_dealloc,
        drop_ctx: fake_drop_ctx,
    };
    (vtable, dropped)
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
        let mut guard = self
            .mu
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *guard = true;
        drop(guard);
        self.cv.notify_all();
    }

    fn wait_timeout(&self, timeout: Duration) -> bool {
        let guard = self
            .mu
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let (g, _) = self
            .cv
            .wait_timeout_while(guard, timeout, |flag| !*flag)
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *g
    }
}

unsafe extern "C" fn notify_signal(ctx: *mut c_void) {
    if !ctx.is_null() {
        let sig = unsafe { &*ctx.cast::<WaitSignal>() };
        sig.notify();
    }
}

const fn sample_tokio_cfg() -> AsgiTokioConfig {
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

const fn sample_host_cap() -> AsgiHostCapacities {
    AsgiHostCapacities {
        max_connections: 16,
        max_concurrent_requests: 16,
        max_queued_requests: 8,
        queue_wait_ms: 500,
        body_frames_per_request: 4,
        max_body_chunk_bytes: 16_384,
        native_byte_buffers: 8,
        native_bytes_per_buffer: 4096,
        max_response_header_fields: 32,
        max_response_header_bytes: 8192,
        max_ws_connections: 4,
        ws_max_message_bytes: 65_536,
        ws_read_buffer_bytes: 16_384,
        ws_write_buffer_bytes: 16_384,
        ws_max_write_buffer_bytes: 65_536,
        ws_max_frame_bytes: 65_536,
        max_scope_extensions: 8,
        drain_timeout_ms: 2000,
        http1_header_timeout_ms: 5000,
        idle_timeout_ms: 10_000,
        protocols: 1,
        enable_websockets: 0,
        enable_lifespan: 1,
        pad: 0,
    }
}

const fn budget_from_floor(floor: &AsgiRustDemand) -> AsgiRustSegmentBudget {
    let host_meta = floor.min_host_meta_bytes + 512 * 1024;
    let tokio = floor.min_tokio_bytes + 128 * 1024;
    let requests = floor.min_requests_bytes + 512 * 1024;
    let bodies = floor.min_bodies_bytes + 512 * 1024;
    let websocket = floor.min_websocket_bytes + 64 * 1024;
    let bridge = floor.min_bridge_bytes + 128 * 1024;
    let sum = host_meta + tokio + requests + bodies + websocket + bridge;
    AsgiRustSegmentBudget {
        total_segment_bytes: sum + 512 * 1024,
        alignment: floor.required_alignment,
        host_meta_bytes: host_meta,
        tokio_bytes: tokio,
        requests_bytes: requests,
        bodies_bytes: bodies,
        websocket_bytes: websocket,
        bridge_bytes: bridge,
        optional_process_bytes: 0,
    }
}

const fn seg_literal(s: &[u8]) -> CAsgiRouteSegment {
    CAsgiRouteSegment {
        kind: ASGI_ROUTE_SEG_LITERAL,
        scalar_kind: ASGI_ROUTE_SCALAR_STRING,
        pad: [0; 6],
        text: AsgiSlice::from_bytes(s),
        pattern: AsgiSlice::empty(),
        default_val: AsgiSlice::empty(),
    }
}

const fn seg_segment(s: &[u8]) -> CAsgiRouteSegment {
    CAsgiRouteSegment {
        kind: ASGI_ROUTE_SEG_SEGMENT,
        scalar_kind: ASGI_ROUTE_SCALAR_STRING,
        pad: [0; 6],
        text: AsgiSlice::from_bytes(s),
        pattern: AsgiSlice::empty(),
        default_val: AsgiSlice::empty(),
    }
}

const fn seg_capture(name: &[u8], scalar_kind: u8, pattern: &[u8]) -> CAsgiRouteSegment {
    CAsgiRouteSegment {
        kind: ASGI_ROUTE_SEG_CAPTURE,
        scalar_kind,
        pad: [0; 6],
        text: AsgiSlice::from_bytes(name),
        pattern: AsgiSlice::from_bytes(pattern),
        default_val: AsgiSlice::empty(),
    }
}

const fn seg_optional_capture(name: &[u8], scalar_kind: u8) -> CAsgiRouteSegment {
    CAsgiRouteSegment {
        kind: ASGI_ROUTE_SEG_OPTIONAL_CAPTURE,
        scalar_kind,
        pad: [0; 6],
        text: AsgiSlice::from_bytes(name),
        pattern: AsgiSlice::empty(),
        default_val: AsgiSlice::empty(),
    }
}

const fn seg_default_capture(
    name: &[u8],
    default_val: &[u8],
    scalar_kind: u8,
) -> CAsgiRouteSegment {
    CAsgiRouteSegment {
        kind: ASGI_ROUTE_SEG_DEFAULT_CAPTURE,
        scalar_kind,
        pad: [0; 6],
        text: AsgiSlice::from_bytes(name),
        pattern: AsgiSlice::empty(),
        default_val: AsgiSlice::from_bytes(default_val),
    }
}

const fn seg_catch_all(name: &[u8]) -> CAsgiRouteSegment {
    CAsgiRouteSegment {
        kind: ASGI_ROUTE_SEG_CATCH_ALL,
        scalar_kind: ASGI_ROUTE_SCALAR_STRING,
        pad: [0; 6],
        text: AsgiSlice::from_bytes(name),
        pattern: AsgiSlice::empty(),
        default_val: AsgiSlice::empty(),
    }
}

fn read_u32_le(bytes: &[u8], offset: usize) -> Option<u32> {
    let slice = bytes.get(offset..offset.checked_add(4)?)?;
    let arr: [u8; 4] = slice.try_into().ok()?;
    Some(u32::from_le_bytes(arr))
}

fn decode_binary_pairs(bytes: &[u8]) -> Result<Vec<(String, String)>, String> {
    let count = read_u32_le(bytes, 0).ok_or_else(|| "missing pair_count".to_owned())?;
    let mut pos = 4usize;
    let mut out = Vec::new();
    for _ in 0..count {
        let klen =
            usize::try_from(read_u32_le(bytes, pos).ok_or_else(|| "truncated key len".to_owned())?)
                .map_err(|e| e.to_string())?;
        pos += 4;
        let kslice = bytes
            .get(pos..pos.checked_add(klen).ok_or_else(|| "overflow".to_owned())?)
            .ok_or_else(|| "truncated key".to_owned())?;
        pos += klen;
        let vlen =
            usize::try_from(read_u32_le(bytes, pos).ok_or_else(|| "truncated val len".to_owned())?)
                .map_err(|e| e.to_string())?;
        pos += 4;
        let vslice = bytes
            .get(pos..pos.checked_add(vlen).ok_or_else(|| "overflow".to_owned())?)
            .ok_or_else(|| "truncated val".to_owned())?;
        pos += vlen;
        out.push((
            String::from_utf8_lossy(kslice).into_owned(),
            String::from_utf8_lossy(vslice).into_owned(),
        ));
    }
    Ok(out)
}

unsafe extern "C" fn release_vec_bytes(ctx: *mut c_void) {
    if !ctx.is_null() {
        drop(unsafe { Box::from_raw(ctx.cast::<Vec<u8>>()) });
    }
}

unsafe fn send_owned_text_response(inv: *mut c_void, status: u16, text: String) -> i32 {
    let hdr = [AsgiHeaderPair {
        name: AsgiSlice::from_bytes(b"content-type"),
        value: AsgiSlice::from_bytes(b"text/plain; charset=utf-8"),
    }];
    if text.is_empty() {
        let empty = AsgiSlice::empty();
        return unsafe {
            asgi_bridge_send_http_complete_static(
                inv,
                status,
                hdr.as_ptr(),
                hdr.len(),
                &raw const empty,
            )
        };
    }
    let boxed = Box::new(text.into_bytes());
    let data = boxed.as_ptr();
    let len = boxed.len();
    let owned = AsgiMojoOwnedBytes {
        data,
        len,
        owner_ctx: Box::into_raw(boxed).cast::<c_void>(),
        release_fn: release_vec_bytes,
    };
    let st = unsafe {
        asgi_bridge_send_http_complete_owned(inv, status, hdr.as_ptr(), hdr.len(), &raw const owned)
    };
    if st != AsgiStatus::Ok.as_i32() {
        unsafe { release_vec_bytes(owned.owner_ctx) };
    }
    st
}

// ---------------------------------------------------------------------------
// Test 1: Typed reversible routing + RFC 3986 reverse URL building
// ---------------------------------------------------------------------------

#[test]
fn route_table_and_reverse_url_rfc3986_and_validation() -> Result<(), String> {
    let table = asgi_route_table_new(0);
    if table.is_null() {
        return Err("asgi_route_table_new returned null".into());
    }

    // Route 10: /items/{id:u64}/tag/{slug:[a-z0-9-]+}
    let segs_10 = [
        seg_literal(b"/items"),
        seg_capture(b"id", ASGI_ROUTE_SCALAR_U64, b""),
        seg_segment(b"tag"),
        seg_capture(b"slug", ASGI_ROUTE_SCALAR_STRING, b"[a-z0-9-]+"),
    ];
    let spec_10 = CAsgiRouteSpec {
        route_id: 10,
        method_mask: ASGI_METHOD_GET,
        segments: segs_10.as_ptr(),
        segment_count: segs_10.len(),
        custom_methods: core::ptr::null(),
        custom_method_count: 0,
        name: AsgiSlice::from_bytes(b"item.tag"),
        authorization: AsgiSlice::empty(),
        allow_anonymous: 1,
        pad: [0; 7],
    };
    let st = unsafe { asgi_route_table_add(table, &raw const spec_10) };
    if st != AsgiStatus::Ok.as_i32() {
        unsafe { asgi_route_table_destroy(table) };
        return Err(format!("add route 10 failed: {st}"));
    }

    // Duplicate route_id rejected with Config
    let dup_st = unsafe { asgi_route_table_add(table, &raw const spec_10) };
    if dup_st != AsgiStatus::Config.as_i32() {
        unsafe { asgi_route_table_destroy(table) };
        return Err(format!(
            "expected Config for duplicate route_id, got {dup_st}"
        ));
    }

    // Conflicting allow_anonymous + authorization rejected with Config
    let bad_auth = CAsgiRouteSpec {
        route_id: 99,
        method_mask: ASGI_METHOD_GET,
        segments: segs_10.as_ptr(),
        segment_count: 1,
        custom_methods: core::ptr::null(),
        custom_method_count: 0,
        name: AsgiSlice::empty(),
        authorization: AsgiSlice::from_bytes(b"admin"),
        allow_anonymous: 1,
        pad: [0; 7],
    };
    let auth_st = unsafe { asgi_route_table_add(table, &raw const bad_auth) };
    if auth_st != AsgiStatus::Config.as_i32() {
        unsafe { asgi_route_table_destroy(table) };
        return Err(format!(
            "expected Config for conflicting auth, got {auth_st}"
        ));
    }

    // Route 11: /escape/{val:string}
    let segs_11 = [
        seg_literal(b"/escape"),
        seg_capture(b"val", ASGI_ROUTE_SCALAR_STRING, b""),
    ];
    let spec_11 = CAsgiRouteSpec {
        route_id: 11,
        method_mask: ASGI_METHOD_GET,
        segments: segs_11.as_ptr(),
        segment_count: segs_11.len(),
        custom_methods: core::ptr::null(),
        custom_method_count: 0,
        name: AsgiSlice::empty(),
        authorization: AsgiSlice::empty(),
        allow_anonymous: 0,
        pad: [0; 7],
    };
    if unsafe { asgi_route_table_add(table, &raw const spec_11) } != AsgiStatus::Ok.as_i32() {
        unsafe { asgi_route_table_destroy(table) };
        return Err("add route 11 failed".into());
    }

    // Route 12: /archive/{year:u64?} (OptionalCapture)
    let segs_12 = [
        seg_literal(b"/archive"),
        seg_optional_capture(b"year", ASGI_ROUTE_SCALAR_U64),
    ];
    let spec_12 = CAsgiRouteSpec {
        route_id: 12,
        method_mask: ASGI_METHOD_GET,
        segments: segs_12.as_ptr(),
        segment_count: segs_12.len(),
        custom_methods: core::ptr::null(),
        custom_method_count: 0,
        name: AsgiSlice::empty(),
        authorization: AsgiSlice::empty(),
        allow_anonymous: 0,
        pad: [0; 7],
    };
    if unsafe { asgi_route_table_add(table, &raw const spec_12) } != AsgiStatus::Ok.as_i32() {
        unsafe { asgi_route_table_destroy(table) };
        return Err("add route 12 failed".into());
    }

    // Route 13: /page/{num:u64=1} (DefaultCapture)
    let segs_13 = [
        seg_literal(b"/page"),
        seg_default_capture(b"num", b"1", ASGI_ROUTE_SCALAR_U64),
    ];
    let spec_13 = CAsgiRouteSpec {
        route_id: 13,
        method_mask: ASGI_METHOD_GET,
        segments: segs_13.as_ptr(),
        segment_count: segs_13.len(),
        custom_methods: core::ptr::null(),
        custom_method_count: 0,
        name: AsgiSlice::empty(),
        authorization: AsgiSlice::empty(),
        allow_anonymous: 0,
        pad: [0; 7],
    };
    if unsafe { asgi_route_table_add(table, &raw const spec_13) } != AsgiStatus::Ok.as_i32() {
        unsafe { asgi_route_table_destroy(table) };
        return Err("add route 13 failed".into());
    }

    // Route 14: /files/{*rest} (CatchAll) + Route 15 UUID capture
    let segs_14 = [seg_literal(b"/files"), seg_catch_all(b"rest")];
    let spec_14 = CAsgiRouteSpec {
        route_id: 14,
        method_mask: ASGI_METHOD_GET,
        segments: segs_14.as_ptr(),
        segment_count: segs_14.len(),
        custom_methods: core::ptr::null(),
        custom_method_count: 0,
        name: AsgiSlice::empty(),
        authorization: AsgiSlice::empty(),
        allow_anonymous: 0,
        pad: [0; 7],
    };
    let segs_15 = [
        seg_literal(b"/uuid"),
        seg_capture(b"id", ASGI_ROUTE_SCALAR_UUID, b""),
    ];
    let spec_15 = CAsgiRouteSpec {
        route_id: 15,
        method_mask: ASGI_METHOD_GET,
        segments: segs_15.as_ptr(),
        segment_count: segs_15.len(),
        custom_methods: core::ptr::null(),
        custom_method_count: 0,
        name: AsgiSlice::empty(),
        authorization: AsgiSlice::empty(),
        allow_anonymous: 0,
        pad: [0; 7],
    };
    if unsafe { asgi_route_table_add(table, &raw const spec_14) } != AsgiStatus::Ok.as_i32()
        || unsafe { asgi_route_table_add(table, &raw const spec_15) } != AsgiStatus::Ok.as_i32()
    {
        unsafe { asgi_route_table_destroy(table) };
        return Err("add routes 14/15 failed".into());
    }

    if unsafe { asgi_route_table_count(table) } != 6 {
        unsafe { asgi_route_table_destroy(table) };
        return Err("expected route count == 6".into());
    }

    let build = |route_id: u32, pairs: &[(&[u8], &[u8])]| -> Result<String, i32> {
        let raw_pairs: Vec<CAsgiParamPair> = pairs
            .iter()
            .map(|(k, v)| CAsgiParamPair {
                name: AsgiSlice::from_bytes(k),
                value: AsgiSlice::from_bytes(v),
            })
            .collect();
        let mut needed = 0usize;
        let probe = unsafe {
            asgi_route_build_path(
                table,
                route_id,
                raw_pairs.as_ptr(),
                raw_pairs.len(),
                core::ptr::null_mut(),
                0,
                &raw mut needed,
            )
        };
        if probe != AsgiStatus::MemoryTooLarge.as_i32() && probe != AsgiStatus::Ok.as_i32() {
            return Err(probe);
        }
        let mut buf = vec![0u8; needed];
        let mut written = 0usize;
        let st = unsafe {
            asgi_route_build_path(
                table,
                route_id,
                raw_pairs.as_ptr(),
                raw_pairs.len(),
                buf.as_mut_ptr(),
                buf.len(),
                &raw mut written,
            )
        };
        if st != AsgiStatus::Ok.as_i32() {
            return Err(st);
        }
        Ok(String::from_utf8_lossy(&buf).into_owned())
    };

    let p10 = build(10, &[(b"id", b"42"), (b"slug", b"rust-mojo")])
        .map_err(|st| format!("route 10 build failed: {st}"))?;
    if p10 != "/items/42/tag/rust-mojo" {
        unsafe { asgi_route_table_destroy(table) };
        return Err(format!("unexpected route 10 path: {p10}"));
    }
    if build(10, &[(b"id", b"not-u64"), (b"slug", b"ok")]).is_ok() {
        unsafe { asgi_route_table_destroy(table) };
        return Err("expected invalid u64 rejection".into());
    }
    if build(10, &[(b"id", b"7"), (b"slug", b"UPPER_BAD")]).is_ok() {
        unsafe { asgi_route_table_destroy(table) };
        return Err("expected regex constraint rejection".into());
    }

    let p11 = build(11, &[(b"val", b"hello world/a?b#c")])
        .map_err(|st| format!("route 11 build failed: {st}"))?;
    if p11 != "/escape/hello%20world%2Fa%3Fb%23c" {
        unsafe { asgi_route_table_destroy(table) };
        return Err(format!("unexpected RFC 3986 escaped path: {p11}"));
    }

    let p12_none = build(12, &[]).map_err(|st| format!("route 12 empty failed: {st}"))?;
    let p12_some =
        build(12, &[(b"year", b"2026")]).map_err(|st| format!("route 12 year failed: {st}"))?;
    if p12_none != "/archive" || p12_some != "/archive/2026" {
        unsafe { asgi_route_table_destroy(table) };
        return Err(format!(
            "unexpected route 12 paths: {p12_none} / {p12_some}"
        ));
    }

    let p13_def = build(13, &[]).map_err(|st| format!("route 13 default failed: {st}"))?;
    let p13_set =
        build(13, &[(b"num", b"5")]).map_err(|st| format!("route 13 explicit failed: {st}"))?;
    if p13_def != "/page/1" || p13_set != "/page/5" {
        unsafe { asgi_route_table_destroy(table) };
        return Err(format!("unexpected route 13 paths: {p13_def} / {p13_set}"));
    }

    let p14 = build(14, &[(b"rest", b"docs/v1/my file.txt")])
        .map_err(|st| format!("route 14 catch-all failed: {st}"))?;
    if p14 != "/files/docs/v1/my%20file.txt" {
        unsafe { asgi_route_table_destroy(table) };
        return Err(format!("unexpected route 14 catch-all: {p14}"));
    }

    let p15 = build(15, &[(b"id", b"550e8400-e29b-41d4-a716-446655440000")])
        .map_err(|st| format!("route 15 uuid failed: {st}"))?;
    if p15 != "/uuid/550e8400-e29b-41d4-a716-446655440000" {
        unsafe { asgi_route_table_destroy(table) };
        return Err(format!("unexpected route 15 uuid: {p15}"));
    }
    if build(15, &[(b"id", b"not-a-uuid")]).is_ok() {
        unsafe { asgi_route_table_destroy(table) };
        return Err("expected invalid uuid rejection".into());
    }

    unsafe { asgi_route_table_destroy(table) };
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 2: FormPolicy::prepared_storage_bytes + URL-encoded pair decoder
// ---------------------------------------------------------------------------

#[test]
fn form_storage_bytes_and_url_encoded_decoder() -> Result<(), String> {
    let policy = CAsgiFormPolicy {
        max_body_bytes: 4096,
        max_fields: 16,
        max_values_per_field: 4,
        max_value_len: 256,
        text_unit: ASGI_TEXT_UNIT_BYTES,
        reject_raw_semicolons: 0,
        pad: [0; 6],
    };
    let mut bytes = 0usize;
    let st = unsafe { asgi_form_prepared_storage_bytes(&raw const policy, &raw mut bytes) };
    if st != AsgiStatus::Ok.as_i32() || bytes == 0 {
        return Err(format!(
            "expected positive prepared_storage_bytes, got st={st} bytes={bytes}"
        ));
    }

    let zero_policy = CAsgiFormPolicy {
        max_fields: 0,
        ..policy
    };
    let bad_st =
        unsafe { asgi_form_prepared_storage_bytes(&raw const zero_policy, &raw mut bytes) };
    if bad_st != AsgiStatus::Config.as_i32() {
        return Err(format!("expected Config for zero max_fields, got {bad_st}"));
    }

    let encoded = AsgiSlice::from_bytes(b"a=hello+world&b=1%2B2&a=second");
    let mut needed = 0usize;
    let mut detail = ASGI_INPUT_ERR_NONE;
    let probe = unsafe {
        asgi_bridge_decode_url_encoded(
            &raw const encoded,
            0,
            core::ptr::null_mut(),
            0,
            &raw mut needed,
            &raw mut detail,
        )
    };
    if probe != AsgiStatus::MemoryTooLarge.as_i32() || needed == 0 {
        return Err(format!(
            "expected 2-phase sizing, got probe={probe} needed={needed}"
        ));
    }
    let mut buf = vec![0u8; needed];
    let mut written = 0usize;
    let ok = unsafe {
        asgi_bridge_decode_url_encoded(
            &raw const encoded,
            0,
            buf.as_mut_ptr(),
            buf.len(),
            &raw mut written,
            &raw mut detail,
        )
    };
    if ok != AsgiStatus::Ok.as_i32() {
        return Err(format!("decode_url_encoded failed: {ok}"));
    }
    let pairs = decode_binary_pairs(&buf)?;
    let expected = vec![
        ("a".to_owned(), "hello world".to_owned()),
        ("a".to_owned(), "second".to_owned()),
        ("b".to_owned(), "1+2".to_owned()),
    ];
    if pairs != expected {
        return Err(format!("decoded pairs mismatch: got {pairs:?}"));
    }

    // Raw semicolon rejected when reject_raw_semicolons = 1
    let semi = AsgiSlice::from_bytes(b"a=1;b=2");
    let rej = unsafe {
        asgi_bridge_decode_url_encoded(
            &raw const semi,
            1,
            core::ptr::null_mut(),
            0,
            &raw mut needed,
            &raw mut detail,
        )
    };
    if rej == AsgiStatus::Ok.as_i32() || rej == AsgiStatus::MemoryTooLarge.as_i32() {
        return Err(format!("expected semicolon rejection, got {rej}"));
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 3: RFC 9110 conditional validators (raw header evaluation & formatting)
// ---------------------------------------------------------------------------

#[test]
fn validators_raw_rfc9110_preconditions_and_formatting() -> Result<(), String> {
    let validators = CAsgiValidators {
        exists: 1,
        has_etag: 1,
        has_last_modified: 1,
        pad: [0; 5],
        etag: AsgiSlice::from_bytes(b"\"v1\""),
        last_modified_unix_secs: 1_700_000_000,
    };
    let get_method = AsgiSlice::from_bytes(b"GET");
    let put_method = AsgiSlice::from_bytes(b"PUT");

    // 1) GET without conditional headers -> Proceed + formatted ETag & Last-Modified
    let mut outcome = 99u8;
    let mut etag_len = 0usize;
    let mut lm_len = 0usize;
    let mut detail = ASGI_INPUT_ERR_NONE;
    let probe = unsafe {
        asgi_bridge_evaluate_validators_raw(
            &raw const get_method,
            core::ptr::null(),
            0,
            &raw const validators,
            &raw mut outcome,
            core::ptr::null_mut(),
            0,
            &raw mut etag_len,
            core::ptr::null_mut(),
            0,
            &raw mut lm_len,
            &raw mut detail,
        )
    };
    if probe != AsgiStatus::MemoryTooLarge.as_i32()
        || outcome != ASGI_COND_PROCEED
        || etag_len == 0
        || lm_len == 0
    {
        return Err(format!(
            "unexpected validator probe: st={probe} outcome={outcome} etag_len={etag_len} lm_len={lm_len}"
        ));
    }
    let mut etag_buf = vec![0u8; etag_len];
    let mut lm_buf = vec![0u8; lm_len];
    let ok = unsafe {
        asgi_bridge_evaluate_validators_raw(
            &raw const get_method,
            core::ptr::null(),
            0,
            &raw const validators,
            &raw mut outcome,
            etag_buf.as_mut_ptr(),
            etag_buf.len(),
            &raw mut etag_len,
            lm_buf.as_mut_ptr(),
            lm_buf.len(),
            &raw mut lm_len,
            &raw mut detail,
        )
    };
    if ok != AsgiStatus::Ok.as_i32() || outcome != ASGI_COND_PROCEED {
        return Err(format!("validator pass 2 failed: {ok}"));
    }
    if etag_buf != b"\"v1\"" {
        return Err(format!(
            "unexpected formatted etag: {:?}",
            String::from_utf8_lossy(&etag_buf)
        ));
    }

    // 2) GET with weak matching If-None-Match -> NotModified (304)
    let inm = [AsgiHeaderPair {
        name: AsgiSlice::from_bytes(b"if-none-match"),
        value: AsgiSlice::from_bytes(b"W/\"v1\""),
    }];
    let st_inm = unsafe {
        asgi_bridge_evaluate_validators_raw(
            &raw const get_method,
            inm.as_ptr(),
            inm.len(),
            &raw const validators,
            &raw mut outcome,
            etag_buf.as_mut_ptr(),
            etag_buf.len(),
            &raw mut etag_len,
            lm_buf.as_mut_ptr(),
            lm_buf.len(),
            &raw mut lm_len,
            &raw mut detail,
        )
    };
    if st_inm != AsgiStatus::Ok.as_i32() || outcome != ASGI_COND_NOT_MODIFIED {
        return Err(format!(
            "expected NotModified, got st={st_inm} outcome={outcome}"
        ));
    }

    // 3) PUT with mismatched If-Match -> PreconditionFailed (412)
    let im = [AsgiHeaderPair {
        name: AsgiSlice::from_bytes(b"if-match"),
        value: AsgiSlice::from_bytes(b"\"v2\""),
    }];
    let st_im = unsafe {
        asgi_bridge_evaluate_validators_raw(
            &raw const put_method,
            im.as_ptr(),
            im.len(),
            &raw const validators,
            &raw mut outcome,
            etag_buf.as_mut_ptr(),
            etag_buf.len(),
            &raw mut etag_len,
            lm_buf.as_mut_ptr(),
            lm_buf.len(),
            &raw mut lm_len,
            &raw mut detail,
        )
    };
    if st_im != AsgiStatus::Ok.as_i32() || outcome != ASGI_COND_PRECONDITION_FAILED {
        return Err(format!(
            "expected PreconditionFailed, got st={st_im} outcome={outcome}"
        ));
    }

    // 4) GET with matching If-Modified-Since -> NotModified
    let ims = [AsgiHeaderPair {
        name: AsgiSlice::from_bytes(b"if-modified-since"),
        value: AsgiSlice::from_bytes(&lm_buf),
    }];
    let st_ims = unsafe {
        asgi_bridge_evaluate_validators_raw(
            &raw const get_method,
            ims.as_ptr(),
            ims.len(),
            &raw const validators,
            &raw mut outcome,
            etag_buf.as_mut_ptr(),
            etag_buf.len(),
            &raw mut etag_len,
            lm_buf.as_mut_ptr(),
            lm_buf.len(),
            &raw mut lm_len,
            &raw mut detail,
        )
    };
    if st_ims != AsgiStatus::Ok.as_i32() || outcome != ASGI_COND_NOT_MODIFIED {
        return Err(format!(
            "expected IMS NotModified, got st={st_ims} outcome={outcome}"
        ));
    }

    // 5) Malformed unquoted ETag rejected with Invalid
    let bad_val = CAsgiValidators {
        etag: AsgiSlice::from_bytes(b"unquoted"),
        ..validators
    };
    let bad_st = unsafe {
        asgi_bridge_evaluate_validators_raw(
            &raw const get_method,
            core::ptr::null(),
            0,
            &raw const bad_val,
            &raw mut outcome,
            core::ptr::null_mut(),
            0,
            &raw mut etag_len,
            core::ptr::null_mut(),
            0,
            &raw mut lm_len,
            &raw mut detail,
        )
    };
    if bad_st != AsgiStatus::Invalid.as_i32() {
        return Err(format!("expected Invalid for malformed ETag, got {bad_st}"));
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 4: RFC 9110 content negotiation & media type validation
// ---------------------------------------------------------------------------

#[test]
fn negotiation_accept_and_media_validation() -> Result<(), String> {
    let mut detail = ASGI_INPUT_ERR_NONE;
    let valid_mt = AsgiSlice::from_bytes(b"text/html; charset=utf-8");
    if unsafe { asgi_bridge_validate_media_type(&raw const valid_mt, &raw mut detail) }
        != AsgiStatus::Ok.as_i32()
    {
        return Err("expected valid text/html media type".into());
    }
    let dup_mt = AsgiSlice::from_bytes(b"text/html; charset=utf-8; charset=ascii");
    if unsafe { asgi_bridge_validate_media_type(&raw const dup_mt, &raw mut detail) }
        == AsgiStatus::Ok.as_i32()
    {
        return Err("expected duplicate parameter media type rejection".into());
    }
    let wild_mt = AsgiSlice::from_bytes(b"text/*");
    if unsafe { asgi_bridge_validate_media_type(&raw const wild_mt, &raw mut detail) }
        == AsgiStatus::Ok.as_i32()
    {
        return Err("expected wildcard media type rejection".into());
    }

    let offers = [
        CAsgiMediaOffer {
            media: AsgiSlice::from_bytes(b"text/html"),
            language: AsgiSlice::from_bytes(b"en"),
        },
        CAsgiMediaOffer {
            media: AsgiSlice::from_bytes(b"application/json"),
            language: AsgiSlice::empty(),
        },
        CAsgiMediaOffer {
            media: AsgiSlice::from_bytes(b"text/html"),
            language: AsgiSlice::from_bytes(b"fr-CA"),
        },
    ];

    // Prefer JSON over HTML
    let hdr_json = [AsgiHeaderPair {
        name: AsgiSlice::from_bytes(b"accept"),
        value: AsgiSlice::from_bytes(b"text/html;q=0.4, application/json;q=0.9"),
    }];
    let mut matched = 0u8;
    let mut idx = 99usize;
    let st = unsafe {
        asgi_bridge_negotiate_accept_headers(
            hdr_json.as_ptr(),
            hdr_json.len(),
            offers.as_ptr(),
            offers.len(),
            &raw mut matched,
            &raw mut idx,
            &raw mut detail,
        )
    };
    if st != AsgiStatus::Ok.as_i32() || matched != 1 || idx != 1 {
        return Err(format!(
            "expected JSON offer 1, got st={st} matched={matched} idx={idx}"
        ));
    }

    // Prefer HTML in French via Accept-Language
    let hdr_fr = [
        AsgiHeaderPair {
            name: AsgiSlice::from_bytes(b"accept"),
            value: AsgiSlice::from_bytes(b"text/html"),
        },
        AsgiHeaderPair {
            name: AsgiSlice::from_bytes(b"accept-language"),
            value: AsgiSlice::from_bytes(b"fr, en;q=0.2"),
        },
    ];
    let st_fr = unsafe {
        asgi_bridge_negotiate_accept_headers(
            hdr_fr.as_ptr(),
            hdr_fr.len(),
            offers.as_ptr(),
            offers.len(),
            &raw mut matched,
            &raw mut idx,
            &raw mut detail,
        )
    };
    if st_fr != AsgiStatus::Ok.as_i32() || matched != 1 || idx != 2 {
        return Err(format!(
            "expected fr HTML offer 2, got st={st_fr} matched={matched} idx={idx}"
        ));
    }

    // Explicit exclusion -> 406 (matched == 0)
    let hdr_406 = [AsgiHeaderPair {
        name: AsgiSlice::from_bytes(b"accept"),
        value: AsgiSlice::from_bytes(b"image/png, */*;q=0"),
    }];
    let st_406 = unsafe {
        asgi_bridge_negotiate_accept_headers(
            hdr_406.as_ptr(),
            hdr_406.len(),
            offers.as_ptr(),
            offers.len(),
            &raw mut matched,
            &raw mut idx,
            &raw mut detail,
        )
    };
    if st_406 != AsgiStatus::Ok.as_i32() || matched != 0 {
        return Err(format!(
            "expected 406 (matched=0), got st={st_406} matched={matched}"
        ));
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 5: Cookies, RFC 9457 Problems, and SSE framing
// ---------------------------------------------------------------------------

#[test]
fn cookies_rfc9457_problems_and_sse_framing() -> Result<(), String> {
    // 1) Set-Cookie formatting + deletion cookie
    let cookie = CAsgiCookieSpec {
        name: AsgiSlice::from_bytes(b"sid"),
        value: AsgiSlice::from_bytes(b"abc123"),
        path: AsgiSlice::from_bytes(b"/"),
        domain: AsgiSlice::from_bytes(b"example.com"),
        max_age_secs: 3600,
        expires_unix_secs: 0,
        has_max_age: 1,
        has_expires: 0,
        secure: 1,
        http_only: 1,
        partitioned: 1,
        same_site: ASGI_SAMESITE_LAX,
        is_deletion: 0,
        pad: 0,
    };
    let mut len = 0usize;
    let probe = unsafe {
        asgi_bridge_format_cookie(&raw const cookie, core::ptr::null_mut(), 0, &raw mut len)
    };
    if probe != AsgiStatus::MemoryTooLarge.as_i32() || len == 0 {
        return Err(format!("cookie probe failed: {probe}"));
    }
    let mut buf = vec![0u8; len];
    let ok = unsafe {
        asgi_bridge_format_cookie(&raw const cookie, buf.as_mut_ptr(), buf.len(), &raw mut len)
    };
    if ok != AsgiStatus::Ok.as_i32() {
        return Err(format!("cookie format failed: {ok}"));
    }
    let formatted = String::from_utf8_lossy(&buf);
    for needle in [
        "sid=abc123",
        "HttpOnly",
        "Secure",
        "SameSite=Lax",
        "Partitioned",
        "Path=/",
        "Domain=example.com",
        "Max-Age=3600",
    ] {
        if !formatted.contains(needle) {
            return Err(format!("cookie missing `{needle}`: {formatted}"));
        }
    }

    let del_cookie = CAsgiCookieSpec {
        name: AsgiSlice::from_bytes(b"sid"),
        value: AsgiSlice::empty(),
        path: AsgiSlice::from_bytes(b"/"),
        domain: AsgiSlice::empty(),
        max_age_secs: 0,
        expires_unix_secs: 0,
        has_max_age: 0,
        has_expires: 0,
        secure: 0,
        http_only: 0,
        partitioned: 0,
        same_site: ASGI_SAMESITE_UNSET,
        is_deletion: 1,
        pad: 0,
    };
    let _ = unsafe {
        asgi_bridge_format_cookie(
            &raw const del_cookie,
            core::ptr::null_mut(),
            0,
            &raw mut len,
        )
    };
    let mut del_buf = vec![0u8; len];
    if unsafe {
        asgi_bridge_format_cookie(
            &raw const del_cookie,
            del_buf.as_mut_ptr(),
            del_buf.len(),
            &raw mut len,
        )
    } != AsgiStatus::Ok.as_i32()
    {
        return Err("deletion cookie format failed".into());
    }
    let del_str = String::from_utf8_lossy(&del_buf);
    if !del_str.contains("sid=") || !del_str.contains("Max-Age=0") {
        return Err(format!("unexpected deletion cookie: {del_str}"));
    }

    // 2) RFC 9457 HttpProblem (422 valid, 200 rejected)
    let prob = CAsgiProblemSpec {
        status: 422,
        has_detail: 1,
        has_instance: 1,
        pad: 0,
        type_uri: AsgiSlice::from_bytes(b"https://example.test/problems/invalid"),
        title: AsgiSlice::from_bytes(b"Unprocessable Input"),
        detail: AsgiSlice::from_bytes(b"quantity must be positive"),
        instance: AsgiSlice::from_bytes(b"/orders/99"),
    };
    let _ = unsafe {
        asgi_bridge_render_problem(&raw const prob, core::ptr::null_mut(), 0, &raw mut len)
    };
    let mut pbuf = vec![0u8; len];
    if unsafe {
        asgi_bridge_render_problem(&raw const prob, pbuf.as_mut_ptr(), pbuf.len(), &raw mut len)
    } != AsgiStatus::Ok.as_i32()
    {
        return Err("render_problem failed".into());
    }
    let pjson = String::from_utf8_lossy(&pbuf);
    if !pjson.contains("\"status\":422")
        || !pjson.contains("Unprocessable Input")
        || !pjson.contains("/orders/99")
    {
        return Err(format!("unexpected problem JSON: {pjson}"));
    }
    let bad_prob = CAsgiProblemSpec {
        status: 200,
        ..prob
    };
    if unsafe {
        asgi_bridge_render_problem(&raw const bad_prob, core::ptr::null_mut(), 0, &raw mut len)
    } != AsgiStatus::Invalid.as_i32()
    {
        return Err("expected 200 problem status rejection".into());
    }

    // 3) RFC 9457 ValidationProblem
    let entries = [
        CAsgiValidationErrorEntry {
            field: AsgiSlice::from_bytes(b"email"),
            message: AsgiSlice::from_bytes(b"invalid format"),
        },
        CAsgiValidationErrorEntry {
            field: AsgiSlice::from_bytes(b"email"),
            message: AsgiSlice::from_bytes(b"must be lowercase"),
        },
    ];
    let vprob = CAsgiValidationProblemSpec {
        status: 400,
        pad: [0; 3],
        title: AsgiSlice::from_bytes(b"Validation Failed"),
        entries: entries.as_ptr(),
        entry_count: entries.len(),
    };
    let _ = unsafe {
        asgi_bridge_render_validation_problem(
            &raw const vprob,
            core::ptr::null_mut(),
            0,
            &raw mut len,
        )
    };
    let mut vbuf = vec![0u8; len];
    if unsafe {
        asgi_bridge_render_validation_problem(
            &raw const vprob,
            vbuf.as_mut_ptr(),
            vbuf.len(),
            &raw mut len,
        )
    } != AsgiStatus::Ok.as_i32()
    {
        return Err("render_validation_problem failed".into());
    }
    let vjson = String::from_utf8_lossy(&vbuf);
    if !vjson.contains("\"status\":400")
        || !vjson.contains("\"email\"")
        || !vjson.contains("invalid format")
    {
        return Err(format!("unexpected validation problem JSON: {vjson}"));
    }

    // 4) SSE framing (multiline CRLF/LF + invalid event CR rejection)
    let sse_policy = CAsgiSsePolicy {
        frame_bytes: 512,
        cursor_bytes: 64,
    };
    let sse_rec = CAsgiSseRecord {
        has_event: 1,
        has_id: 1,
        has_retry: 1,
        pad: [0; 5],
        retry_ms: 2500,
        event: AsgiSlice::from_bytes(b"update"),
        id: AsgiSlice::from_bytes(b"evt-1"),
        data: AsgiSlice::from_bytes(b"line1\r\nline2\nline3"),
    };
    let mut detail = ASGI_INPUT_ERR_NONE;
    let _ = unsafe {
        asgi_bridge_encode_sse_record(
            &raw const sse_rec,
            &raw const sse_policy,
            core::ptr::null_mut(),
            0,
            &raw mut len,
            &raw mut detail,
        )
    };
    let mut sbuf = vec![0u8; len];
    if unsafe {
        asgi_bridge_encode_sse_record(
            &raw const sse_rec,
            &raw const sse_policy,
            sbuf.as_mut_ptr(),
            sbuf.len(),
            &raw mut len,
            &raw mut detail,
        )
    } != AsgiStatus::Ok.as_i32()
    {
        return Err("encode_sse_record failed".into());
    }
    let expected_sse =
        "event: update\nid: evt-1\nretry: 2500\ndata: line1\ndata: line2\ndata: line3\n\n";
    if sbuf != expected_sse.as_bytes() {
        return Err(format!(
            "unexpected SSE frame: {:?}",
            String::from_utf8_lossy(&sbuf)
        ));
    }

    let bad_sse = CAsgiSseRecord {
        event: AsgiSlice::from_bytes(b"bad\nevent"),
        ..sse_rec
    };
    if unsafe {
        asgi_bridge_encode_sse_record(
            &raw const bad_sse,
            &raw const sse_policy,
            core::ptr::null_mut(),
            0,
            &raw mut len,
            &raw mut detail,
        )
    } != AsgiStatus::Invalid.as_i32()
    {
        return Err("expected invalid SSE event with newline to fail".into());
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 6: Full live TCP Phase 0A suite (Routing, Form + BodyClaimed, Fields,
//         Streaming Multipart w/ Unread-Part Drain, Accounted Multipart,
//         SSE Cursor + Stream, File Range 200/206/416/If-Range/304/HEAD)
// ---------------------------------------------------------------------------

struct Phase0aAppState {
    temp_file_path: String,
    body_claimed_verified: AtomicBool,
}

enum MpStreamPhase {
    Opening,
    NextPart,
    ReadingPart {
        name: String,
        filename: String,
        buf: Vec<u8>,
    },
}

enum Phase0aDriverKind {
    Lifespan {
        started: bool,
    },
    UsersRoute,
    FormRoute,
    MultipartStreamRoute {
        reader: *mut MultipartStreamHandle,
        phase: MpStreamPhase,
        summary: Vec<String>,
    },
    MultipartAccountedRoute,
    SseRoute {
        stage: u8,
        cursor: String,
    },
    FileRangeRoute,
}

struct Phase0aDriver {
    app: *const Phase0aAppState,
    inv: *mut c_void,
    kind: Phase0aDriverKind,
}

impl Drop for Phase0aDriver {
    fn drop(&mut self) {
        if let Phase0aDriverKind::MultipartStreamRoute { reader, .. } = &mut self.kind
            && !reader.is_null()
        {
            unsafe { asgi_bridge_multipart_close(*reader) };
            *reader = core::ptr::null_mut();
        }
    }
}

fn read_matched_route_id(inv: *mut c_void) -> Option<(u32, Vec<(String, String)>)> {
    let mut entry = core::mem::MaybeUninit::<AsgiExtensionEntry>::zeroed();
    if unsafe { asgi_invocation_extension_find(inv, EXT_ASGI_ROUTE_MATCH, entry.as_mut_ptr()) }
        != AsgiStatus::Ok.as_i32()
    {
        return None;
    }
    let entry = unsafe { entry.assume_init() };
    let bytes = unsafe { entry.data.as_bytes() }?;
    let route_id = read_u32_le(bytes, 0)?;
    let captures = decode_binary_pairs(bytes.get(4..)?).ok()?;
    Some((route_id, captures))
}

unsafe extern "C" fn phase0a_start(
    app_ctx: *mut c_void,
    rust_invocation: *mut c_void,
    scope_kind: u8,
    _scope_view: *const AsgiScopeHeaderView,
    _wake_ctx: *mut c_void,
    _wake_fn: AsgiWakeFn,
    _out_quick_reply: *mut AsgiQuickReply,
    out_driver: *mut *mut c_void,
) -> i32 {
    let app = app_ctx.cast::<Phase0aAppState>();
    let kind = match scope_kind {
        ASGI_SCOPE_LIFESPAN => Phase0aDriverKind::Lifespan { started: false },
        ASGI_SCOPE_HTTP => match read_matched_route_id(rust_invocation).map(|(id, _)| id) {
            Some(1) => Phase0aDriverKind::UsersRoute,
            Some(2) => Phase0aDriverKind::FormRoute,
            Some(3) => Phase0aDriverKind::MultipartStreamRoute {
                reader: core::ptr::null_mut(),
                phase: MpStreamPhase::Opening,
                summary: Vec::new(),
            },
            Some(4) => Phase0aDriverKind::MultipartAccountedRoute,
            Some(5) => Phase0aDriverKind::SseRoute {
                stage: 0,
                cursor: String::new(),
            },
            Some(6) => Phase0aDriverKind::FileRangeRoute,
            _ => return AsgiStatus::Protocol.as_i32(),
        },
        _ => return AsgiStatus::Protocol.as_i32(),
    };
    let drv = Box::new(Phase0aDriver {
        app,
        inv: rust_invocation,
        kind,
    });
    unsafe { out_driver.write(Box::into_raw(drv).cast::<c_void>()) };
    AsgiStatus::Ok.as_i32()
}

unsafe fn extract_field_string(
    inv: *mut c_void,
    source: u8,
    cardinality: u8,
    name: &[u8],
) -> Result<Option<String>, i32> {
    let name_slice = AsgiSlice::from_bytes(name);
    let mut needed = 0usize;
    let mut present = 0u8;
    let mut detail = ASGI_INPUT_ERR_NONE;
    let probe = unsafe {
        asgi_bridge_extract_field(
            inv,
            source,
            cardinality,
            &raw const name_slice,
            4,
            128,
            ASGI_TEXT_UNIT_BYTES,
            core::ptr::null_mut(),
            0,
            &raw mut needed,
            &raw mut present,
            &raw mut detail,
        )
    };
    if probe != AsgiStatus::Ok.as_i32() && probe != AsgiStatus::MemoryTooLarge.as_i32() {
        return Err(probe);
    }
    if present == 0 {
        return Ok(None);
    }
    let mut buf = vec![0u8; needed];
    let mut written = 0usize;
    let st = unsafe {
        asgi_bridge_extract_field(
            inv,
            source,
            cardinality,
            &raw const name_slice,
            4,
            128,
            ASGI_TEXT_UNIT_BYTES,
            buf.as_mut_ptr(),
            buf.len(),
            &raw mut written,
            &raw mut present,
            &raw mut detail,
        )
    };
    if st != AsgiStatus::Ok.as_i32() {
        return Err(st);
    }
    Ok(Some(String::from_utf8_lossy(&buf).into_owned()))
}

unsafe extern "C" fn phase0a_poll(mojo_driver: *mut c_void) -> i32 {
    let drv = unsafe { &mut *mojo_driver.cast::<Phase0aDriver>() };
    let app = unsafe { &*drv.app };

    match &mut drv.kind {
        Phase0aDriverKind::Lifespan { started } => {
            let mut ev = AsgiReceiveEvent::default();
            let st = unsafe { asgi_bridge_try_receive(drv.inv, &raw mut ev) };
            if st == AsgiStatus::Pending.as_i32() {
                return AsgiStatus::Pending.as_i32();
            }
            if ev.kind == ASGI_EVENT_LIFESPAN_STARTUP && !*started {
                *started = true;
                let empty = AsgiSlice::empty();
                let _ = unsafe {
                    asgi_bridge_send_lifespan(
                        drv.inv,
                        ASGI_LIFESPAN_STARTUP_COMPLETE,
                        &raw const empty,
                    )
                };
                return AsgiStatus::Pending.as_i32();
            }
            if ev.kind == ASGI_EVENT_LIFESPAN_SHUTDOWN {
                let empty = AsgiSlice::empty();
                let _ = unsafe {
                    asgi_bridge_send_lifespan(
                        drv.inv,
                        ASGI_LIFESPAN_SHUTDOWN_COMPLETE,
                        &raw const empty,
                    )
                };
                return AsgiStatus::Ok.as_i32();
            }
            AsgiStatus::Pending.as_i32()
        }
        Phase0aDriverKind::UsersRoute => {
            let Some((route_id, caps)) = read_matched_route_id(drv.inv) else {
                return unsafe { send_owned_text_response(drv.inv, 500, "missing match".into()) };
            };
            let id_cap_name = AsgiSlice::from_bytes(b"id");
            let mut cap_len = 0usize;
            let _ = unsafe {
                asgi_invocation_path_capture(
                    drv.inv,
                    &raw const id_cap_name,
                    core::ptr::null_mut(),
                    0,
                    &raw mut cap_len,
                )
            };
            let mut cap_buf = vec![0u8; cap_len];
            let _ = unsafe {
                asgi_invocation_path_capture(
                    drv.inv,
                    &raw const id_cap_name,
                    cap_buf.as_mut_ptr(),
                    cap_buf.len(),
                    &raw mut cap_len,
                )
            };
            let path_cap = String::from_utf8_lossy(&cap_buf).into_owned();
            let q = unsafe {
                extract_field_string(drv.inv, ASGI_FIELD_SOURCE_QUERY, ASGI_FIELD_REQUIRED, b"q")
            }
            .ok()
            .flatten()
            .unwrap_or_default();
            let tag = unsafe {
                extract_field_string(
                    drv.inv,
                    ASGI_FIELD_SOURCE_HEADER,
                    ASGI_FIELD_OPTIONAL,
                    b"x-tag",
                )
            }
            .ok()
            .flatten()
            .unwrap_or_else(|| "none".into());
            let sid = unsafe {
                extract_field_string(
                    drv.inv,
                    ASGI_FIELD_SOURCE_COOKIE,
                    ASGI_FIELD_OPTIONAL,
                    b"sid",
                )
            }
            .ok()
            .flatten()
            .unwrap_or_else(|| "none".into());
            let flag_name = AsgiSlice::from_bytes(b"verbose");
            let mut flag_len = 0usize;
            let mut flag_present = 0u8;
            let mut flag_detail = ASGI_INPUT_ERR_NONE;
            let _ = unsafe {
                asgi_bridge_extract_field(
                    drv.inv,
                    ASGI_FIELD_SOURCE_QUERY,
                    ASGI_FIELD_FLAG,
                    &raw const flag_name,
                    1,
                    16,
                    ASGI_TEXT_UNIT_BYTES,
                    core::ptr::null_mut(),
                    0,
                    &raw mut flag_len,
                    &raw mut flag_present,
                    &raw mut flag_detail,
                )
            };
            let ext_id = caps.first().map_or("", |(_, v)| v.as_str());
            let body = format!(
                "route={route_id};ext_id={ext_id};cap={path_cap};q={q};tag={tag};sid={sid};verbose={flag_present}"
            );
            unsafe { send_owned_text_response(drv.inv, 200, body) }
        }
        Phase0aDriverKind::FormRoute => {
            let policy = CAsgiFormPolicy {
                max_body_bytes: 4096,
                max_fields: 16,
                max_values_per_field: 4,
                max_value_len: 256,
                text_unit: ASGI_TEXT_UNIT_BYTES,
                reject_raw_semicolons: 0,
                pad: [0; 6],
            };
            let mut needed = 0usize;
            let mut detail = ASGI_INPUT_ERR_NONE;
            let probe = unsafe {
                asgi_bridge_read_form(
                    drv.inv,
                    &raw const policy,
                    core::ptr::null_mut(),
                    0,
                    &raw mut needed,
                    &raw mut detail,
                )
            };
            if probe == AsgiStatus::Pending.as_i32() {
                return AsgiStatus::Pending.as_i32();
            }
            if probe != AsgiStatus::Ok.as_i32() && probe != AsgiStatus::MemoryTooLarge.as_i32() {
                return unsafe {
                    send_owned_text_response(drv.inv, 400, format!("form_err={probe}:{detail}"))
                };
            }
            let mut buf = vec![0u8; needed];
            let mut written = 0usize;
            let st = unsafe {
                asgi_bridge_read_form(
                    drv.inv,
                    &raw const policy,
                    buf.as_mut_ptr(),
                    buf.len(),
                    &raw mut written,
                    &raw mut detail,
                )
            };
            if st != AsgiStatus::Ok.as_i32() {
                return unsafe { send_owned_text_response(drv.inv, 500, format!("copy_err={st}")) };
            }
            // Verify strict single-consumer BodyClaimed mutual exclusion via raw try_receive
            let mut ev = AsgiReceiveEvent::default();
            let recv_st = unsafe { asgi_bridge_try_receive(drv.inv, &raw mut ev) };
            if recv_st == AsgiStatus::Protocol.as_i32() {
                app.body_claimed_verified.store(true, Ordering::Release);
            }
            let summary = decode_binary_pairs(&buf).map_or_else(
                |e| e,
                |pairs| {
                    pairs
                        .into_iter()
                        .map(|(k, v)| format!("{k}={v}"))
                        .collect::<Vec<_>>()
                        .join(",")
                },
            );
            unsafe { send_owned_text_response(drv.inv, 200, summary) }
        }
        Phase0aDriverKind::MultipartStreamRoute {
            reader,
            phase,
            summary,
        } => loop {
            let mut detail = ASGI_INPUT_ERR_NONE;
            match phase {
                MpStreamPhase::Opening => {
                    if reader.is_null() {
                        let policy = CAsgiMultipartPolicy {
                            max_body_bytes: 32_768,
                            max_part_bytes: 8192,
                            max_header_bytes: 2048,
                            max_headers: 16,
                            max_parts: 8,
                            max_field_bytes: 4096,
                            memory_bytes: 16_384,
                        };
                        let mut out_st = 0i32;
                        let h = unsafe {
                            asgi_bridge_multipart_open(
                                drv.inv,
                                &raw const policy,
                                &raw mut out_st,
                                &raw mut detail,
                            )
                        };
                        if h.is_null() || out_st != AsgiStatus::Ok.as_i32() {
                            return unsafe {
                                send_owned_text_response(
                                    drv.inv,
                                    400,
                                    format!("mp_open_err={out_st}:{detail}"),
                                )
                            };
                        }
                        *reader = h;
                    }
                    let st = unsafe { asgi_bridge_multipart_poll_open(*reader, &raw mut detail) };
                    if st == AsgiStatus::Pending.as_i32() {
                        return AsgiStatus::Pending.as_i32();
                    }
                    if st != AsgiStatus::Ok.as_i32() {
                        return unsafe {
                            send_owned_text_response(
                                drv.inv,
                                400,
                                format!("mp_poll_open_err={st}:{detail}"),
                            )
                        };
                    }
                    *phase = MpStreamPhase::NextPart;
                }
                MpStreamPhase::NextPart => {
                    let mut has_part = 0u8;
                    let mut info = CAsgiMultipartPartInfo::empty();
                    let st = unsafe {
                        asgi_bridge_multipart_next_part(
                            *reader,
                            &raw mut has_part,
                            &raw mut info,
                            &raw mut detail,
                        )
                    };
                    if st == AsgiStatus::Pending.as_i32() {
                        return AsgiStatus::Pending.as_i32();
                    }
                    if st != AsgiStatus::Ok.as_i32() {
                        return unsafe {
                            send_owned_text_response(
                                drv.inv,
                                400,
                                format!("mp_next_err={st}:{detail}"),
                            )
                        };
                    }
                    if has_part == 0 {
                        unsafe { asgi_bridge_multipart_close(*reader) };
                        *reader = core::ptr::null_mut();
                        return unsafe {
                            send_owned_text_response(drv.inv, 200, summary.join("|"))
                        };
                    }
                    let name = unsafe { info.name.as_bytes() }
                        .map_or_default(|b| String::from_utf8_lossy(b).into_owned());
                    let filename = if info.has_file_name != 0 {
                        unsafe { info.file_name.as_bytes() }
                            .map_or_default(|b| String::from_utf8_lossy(b).into_owned())
                    } else {
                        String::new()
                    };
                    // Deliberately skip reading `skip_me` to exercise mandatory unread-part draining
                    if name == "skip_me" {
                        summary.push("skipped:skip_me".into());
                        *phase = MpStreamPhase::NextPart;
                    } else {
                        *phase = MpStreamPhase::ReadingPart {
                            name,
                            filename,
                            buf: Vec::new(),
                        };
                    }
                }
                MpStreamPhase::ReadingPart {
                    name,
                    filename,
                    buf,
                } => {
                    let mut has_chunk = 0u8;
                    let mut chunk = AsgiForeignBytes::empty();
                    let st = unsafe {
                        asgi_bridge_multipart_read_chunk(
                            *reader,
                            &raw mut has_chunk,
                            &raw mut chunk,
                            &raw mut detail,
                        )
                    };
                    if st == AsgiStatus::Pending.as_i32() {
                        return AsgiStatus::Pending.as_i32();
                    }
                    if st != AsgiStatus::Ok.as_i32() {
                        return unsafe {
                            send_owned_text_response(
                                drv.inv,
                                400,
                                format!("mp_chunk_err={st}:{detail}"),
                            )
                        };
                    }
                    if has_chunk == 0 {
                        let text = String::from_utf8_lossy(buf).into_owned();
                        summary.push(format!("{name}({filename})={text}"));
                        *phase = MpStreamPhase::NextPart;
                    } else {
                        if !chunk.data.is_null() && chunk.len > 0 {
                            let bytes =
                                unsafe { core::slice::from_raw_parts(chunk.data, chunk.len) };
                            buf.extend_from_slice(bytes);
                        }
                        if !chunk.lease_handle.is_null() {
                            unsafe { asgi_foreign_bytes_release(chunk.lease_handle) };
                        }
                    }
                }
            }
        },
        Phase0aDriverKind::MultipartAccountedRoute => {
            let policy = CAsgiAccountedMultipartPolicy {
                multipart: CAsgiMultipartPolicy {
                    max_body_bytes: 16_384,
                    max_part_bytes: 4096,
                    max_header_bytes: 1024,
                    max_headers: 16,
                    max_parts: 8,
                    max_field_bytes: 2048,
                    memory_bytes: 8192,
                },
                max_fields: 8,
                max_values_per_field: 4,
                max_value_bytes: 1024,
                file_memory_bytes: 4096,
            };
            let mut needed = 0usize;
            let mut detail = ASGI_INPUT_ERR_NONE;
            let probe = unsafe {
                asgi_bridge_read_accounted_multipart_fields(
                    drv.inv,
                    &raw const policy,
                    core::ptr::null_mut(),
                    0,
                    &raw mut needed,
                    &raw mut detail,
                )
            };
            if probe == AsgiStatus::Pending.as_i32() {
                return AsgiStatus::Pending.as_i32();
            }
            if probe != AsgiStatus::Ok.as_i32() && probe != AsgiStatus::MemoryTooLarge.as_i32() {
                return unsafe {
                    send_owned_text_response(drv.inv, 400, format!("acct_mp_err={probe}:{detail}"))
                };
            }
            let mut buf = vec![0u8; needed];
            let mut written = 0usize;
            let st = unsafe {
                asgi_bridge_read_accounted_multipart_fields(
                    drv.inv,
                    &raw const policy,
                    buf.as_mut_ptr(),
                    buf.len(),
                    &raw mut written,
                    &raw mut detail,
                )
            };
            if st != AsgiStatus::Ok.as_i32() {
                return unsafe { send_owned_text_response(drv.inv, 500, format!("copy={st}")) };
            }
            let out = decode_binary_pairs(&buf).map_or_else(
                |e| e,
                |pairs| {
                    pairs
                        .into_iter()
                        .map(|(k, v)| format!("{k}={v}"))
                        .collect::<Vec<_>>()
                        .join(",")
                },
            );
            unsafe { send_owned_text_response(drv.inv, 200, out) }
        }
        Phase0aDriverKind::SseRoute { stage, cursor } => {
            let sse_policy = CAsgiSsePolicy {
                frame_bytes: 512,
                cursor_bytes: 64,
            };
            loop {
                let mut detail = ASGI_INPUT_ERR_NONE;
                if *stage == 0 {
                    let mut clen = 0usize;
                    let mut present = 0u8;
                    let _ = unsafe {
                        asgi_bridge_sse_cursor(
                            drv.inv,
                            &raw const sse_policy,
                            core::ptr::null_mut(),
                            0,
                            &raw mut clen,
                            &raw mut present,
                            &raw mut detail,
                        )
                    };
                    if present != 0 && clen > 0 {
                        let mut cbuf = vec![0u8; clen];
                        let mut written = 0usize;
                        let _ = unsafe {
                            asgi_bridge_sse_cursor(
                                drv.inv,
                                &raw const sse_policy,
                                cbuf.as_mut_ptr(),
                                cbuf.len(),
                                &raw mut written,
                                &raw mut present,
                                &raw mut detail,
                            )
                        };
                        *cursor = String::from_utf8_lossy(&cbuf).into_owned();
                    }
                    let hdr = [AsgiHeaderPair {
                        name: AsgiSlice::from_bytes(b"content-type"),
                        value: AsgiSlice::from_bytes(b"text/event-stream; charset=utf-8"),
                    }];
                    let st = unsafe {
                        asgi_bridge_send_http_start(drv.inv, 200, hdr.as_ptr(), hdr.len(), 0)
                    };
                    if st == AsgiStatus::Pending.as_i32() {
                        return AsgiStatus::Pending.as_i32();
                    }
                    if st != AsgiStatus::Ok.as_i32() {
                        return st;
                    }
                    *stage = 1;
                } else if *stage == 1 {
                    let rec = CAsgiSseRecord {
                        has_event: 1,
                        has_id: u8::from(!cursor.is_empty()),
                        has_retry: 0,
                        pad: [0; 5],
                        retry_ms: 0,
                        event: AsgiSlice::from_bytes(b"resume"),
                        id: AsgiSlice::from_bytes(cursor.as_bytes()),
                        data: AsgiSlice::from_bytes(b"first"),
                    };
                    let st = unsafe {
                        asgi_bridge_send_http_sse(
                            drv.inv,
                            &raw const rec,
                            &raw const sse_policy,
                            1,
                            &raw mut detail,
                        )
                    };
                    if st == AsgiStatus::Pending.as_i32() {
                        return AsgiStatus::Pending.as_i32();
                    }
                    if st != AsgiStatus::Ok.as_i32() {
                        return st;
                    }
                    *stage = 2;
                } else {
                    let rec = CAsgiSseRecord {
                        has_event: 1,
                        has_id: 1,
                        has_retry: 0,
                        pad: [0; 5],
                        retry_ms: 0,
                        event: AsgiSlice::from_bytes(b"done"),
                        id: AsgiSlice::from_bytes(b"cur-8"),
                        data: AsgiSlice::from_bytes(b"alpha\nbeta"),
                    };
                    let st = unsafe {
                        asgi_bridge_send_http_sse(
                            drv.inv,
                            &raw const rec,
                            &raw const sse_policy,
                            0,
                            &raw mut detail,
                        )
                    };
                    if st == AsgiStatus::Pending.as_i32() {
                        return AsgiStatus::Pending.as_i32();
                    }
                    return st;
                }
            }
        }
        Phase0aDriverKind::FileRangeRoute => {
            let validators = CAsgiValidators {
                exists: 1,
                has_etag: 1,
                has_last_modified: 0,
                pad: [0; 5],
                etag: AsgiSlice::from_bytes(b"\"file-v1\""),
                last_modified_unix_secs: 0,
            };
            let spec = CAsgiFileRangeSpec {
                path: AsgiSlice::from_bytes(app.temp_file_path.as_bytes()),
                content_type: AsgiSlice::from_bytes(b"text/plain; charset=utf-8"),
                headers: core::ptr::null(),
                header_count: 0,
                validators: &raw const validators,
            };
            unsafe { asgi_bridge_send_file_range(drv.inv, &raw const spec) }
        }
    }
}

const unsafe extern "C" fn phase0a_cancel(_mojo_driver: *mut c_void) {}

unsafe extern "C" fn phase0a_destroy(mojo_driver: *mut c_void) {
    if !mojo_driver.is_null() {
        drop(unsafe { Box::from_raw(mojo_driver.cast::<Phase0aDriver>()) });
    }
}

async fn send_http1_raw(port: u16, req_bytes: &[u8]) -> Result<String, String> {
    let mut s = tokio::net::TcpStream::connect(("127.0.0.1", port))
        .await
        .map_err(|e| format!("connect: {e}"))?;
    s.write_all(req_bytes)
        .await
        .map_err(|e| format!("write: {e}"))?;
    let mut resp = Vec::new();
    s.read_to_end(&mut resp)
        .await
        .map_err(|e| format!("read: {e}"))?;
    Ok(String::from_utf8_lossy(&resp).into_owned())
}

#[test]
fn live_tcp_routing_forms_multipart_fields_sse_and_file_range() -> Result<(), String> {
    {
        let probe = std::net::TcpListener::bind("127.0.0.1:0")
            .map_err(|e| format!("loopback TCP bind failed: {e}"))?;
        drop(probe);
    }

    // Create deterministic temp file for RFC 9110 Range delivery tests
    let unique_ns = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0u128, |d| d.as_nanos());
    let temp_path = std::env::temp_dir().join(format!(
        "asgi_phase0a_range_{}_{}.txt",
        std::process::id(),
        unique_ns
    ));
    let file_content = b"0123456789abcdefghij";
    std::fs::write(&temp_path, file_content).map_err(|e| format!("write temp file: {e}"))?;
    let temp_path_str = temp_path.to_string_lossy().into_owned();

    let tokio_cfg = sample_tokio_cfg();
    let cap = sample_host_cap();
    let floor = compute_rust_demand(&tokio_cfg, &cap).map_err(|e| format!("{e:?}"))?;
    let budget = budget_from_floor(&floor);
    let (vtable, seg_dropped) = make_segment_vtable(budget.total_segment_bytes + 4 * 1024 * 1024);

    let mut st = -1;
    let rt = unsafe {
        asgi_tokio_runtime_create(
            &raw const vtable,
            &raw const budget,
            &raw const tokio_cfg,
            &raw mut st,
        )
    };
    if rt.is_null() || st != AsgiStatus::Ok.as_i32() {
        let _ = std::fs::remove_file(&temp_path);
        return Err(format!("runtime create failed: {st}"));
    }

    // Build typed reversible route table mounted onto effect_server::Router
    let table = asgi_route_table_new(0);
    let r1_segs = [
        seg_literal(b"/users"),
        seg_capture(b"id", ASGI_ROUTE_SCALAR_U64, b""),
    ];
    let r2_segs = [seg_literal(b"/form")];
    let r3_segs = [seg_literal(b"/multipart/stream")];
    let r4_segs = [seg_literal(b"/multipart/accounted")];
    let r5_segs = [seg_literal(b"/sse")];
    let r6_segs = [seg_literal(b"/file")];
    let specs = [
        CAsgiRouteSpec {
            route_id: 1,
            method_mask: ASGI_METHOD_GET,
            segments: r1_segs.as_ptr(),
            segment_count: r1_segs.len(),
            custom_methods: core::ptr::null(),
            custom_method_count: 0,
            name: AsgiSlice::from_bytes(b"users.show"),
            authorization: AsgiSlice::empty(),
            allow_anonymous: 1,
            pad: [0; 7],
        },
        CAsgiRouteSpec {
            route_id: 2,
            method_mask: ASGI_METHOD_POST,
            segments: r2_segs.as_ptr(),
            segment_count: r2_segs.len(),
            custom_methods: core::ptr::null(),
            custom_method_count: 0,
            name: AsgiSlice::empty(),
            authorization: AsgiSlice::empty(),
            allow_anonymous: 0,
            pad: [0; 7],
        },
        CAsgiRouteSpec {
            route_id: 3,
            method_mask: ASGI_METHOD_POST,
            segments: r3_segs.as_ptr(),
            segment_count: r3_segs.len(),
            custom_methods: core::ptr::null(),
            custom_method_count: 0,
            name: AsgiSlice::empty(),
            authorization: AsgiSlice::empty(),
            allow_anonymous: 0,
            pad: [0; 7],
        },
        CAsgiRouteSpec {
            route_id: 4,
            method_mask: ASGI_METHOD_POST,
            segments: r4_segs.as_ptr(),
            segment_count: r4_segs.len(),
            custom_methods: core::ptr::null(),
            custom_method_count: 0,
            name: AsgiSlice::empty(),
            authorization: AsgiSlice::empty(),
            allow_anonymous: 0,
            pad: [0; 7],
        },
        CAsgiRouteSpec {
            route_id: 5,
            method_mask: ASGI_METHOD_GET,
            segments: r5_segs.as_ptr(),
            segment_count: r5_segs.len(),
            custom_methods: core::ptr::null(),
            custom_method_count: 0,
            name: AsgiSlice::empty(),
            authorization: AsgiSlice::empty(),
            allow_anonymous: 0,
            pad: [0; 7],
        },
        CAsgiRouteSpec {
            route_id: 6,
            method_mask: ASGI_METHOD_GET,
            segments: r6_segs.as_ptr(),
            segment_count: r6_segs.len(),
            custom_methods: core::ptr::null(),
            custom_method_count: 0,
            name: AsgiSlice::empty(),
            authorization: AsgiSlice::empty(),
            allow_anonymous: 0,
            pad: [0; 7],
        },
    ];
    for spec in &specs {
        if unsafe { asgi_route_table_add(table, core::ptr::from_ref(spec)) }
            != AsgiStatus::Ok.as_i32()
        {
            unsafe {
                asgi_route_table_destroy(table);
                asgi_tokio_runtime_destroy(rt);
            }
            let _ = std::fs::remove_file(&temp_path);
            return Err("failed to add route to table".into());
        }
    }

    let ext_list = asgi_extensions_new();
    let attach_st = unsafe { asgi_extensions_set_route_table(ext_list, table) };
    unsafe { asgi_route_table_destroy(table) };
    if attach_st != AsgiStatus::Ok.as_i32() {
        unsafe {
            asgi_extensions_destroy(ext_list);
            asgi_tokio_runtime_destroy(rt);
        }
        let _ = std::fs::remove_file(&temp_path);
        return Err(format!("attach route table failed: {attach_st}"));
    }

    let app_state = Box::new(Phase0aAppState {
        temp_file_path: temp_path_str,
        body_claimed_verified: AtomicBool::new(false),
    });
    let app_vtable = AsgiAppVTable {
        app_ctx: core::ptr::from_ref(&*app_state).cast_mut().cast::<c_void>(),
        start: phase0a_start,
        poll: phase0a_poll,
        cancel: phase0a_cancel,
        destroy: phase0a_destroy,
        fast_sync: None,
    };

    let ready_sig = Box::new(WaitSignal::new());
    let ready_ptr = core::ptr::from_ref(&*ready_sig).cast_mut().cast::<c_void>();
    let bind_slice = AsgiSlice::from_bytes(b"127.0.0.1:0");
    let host = unsafe {
        asgi_host_start(
            rt,
            &raw const cap,
            &raw const app_vtable,
            &raw const bind_slice,
            core::ptr::null(),
            ext_list,
            ready_ptr,
            notify_signal,
            &raw mut st,
        )
    };
    unsafe { asgi_extensions_destroy(ext_list) };
    if host.is_null() || st != AsgiStatus::Ok.as_i32() {
        unsafe { asgi_tokio_runtime_destroy(rt) };
        let _ = std::fs::remove_file(&temp_path);
        return Err(format!("host start failed: {st}"));
    }

    if !ready_sig.wait_timeout(Duration::from_secs(5)) {
        unsafe {
            asgi_host_destroy(host);
            asgi_tokio_runtime_destroy(rt);
        }
        let _ = std::fs::remove_file(&temp_path);
        return Err("host did not become ready".into());
    }
    let mut bound = AsgiBoundAddr::default();
    let ready_st = unsafe { asgi_host_poll_ready(host, &raw mut bound) };
    if ready_st != AsgiStatus::Ok.as_i32() || bound.port == 0 {
        unsafe {
            asgi_host_destroy(host);
            asgi_tokio_runtime_destroy(rt);
        }
        let _ = std::fs::remove_file(&temp_path);
        return Err(format!("host poll_ready failed: {ready_st}"));
    }

    let port = bound.port;
    let client_rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| e.to_string())?;

    let test_res: Result<(), String> = client_rt.block_on(async move {
        // 1) Matched typed route + EXT_ASGI_ROUTE_MATCH + path_capture + Query/Header/Cookie fields
        let r1 = send_http1_raw(
            port,
            b"GET /users/42?q=hello&verbose HTTP/1.1\r\nHost: localhost\r\nx-tag: alpha\r\nCookie: sid=tok9\r\nConnection: close\r\n\r\n",
        )
        .await?;
        if !r1.starts_with("HTTP/1.1 200")
            || !r1.contains("route=1;ext_id=42;cap=42;q=hello;tag=alpha;sid=tok9;verbose=1")
        {
            return Err(format!("unexpected /users/42 response: {r1:?}"));
        }

        // 2) Automatic HEAD-to-GET dispatch with empty body
        let r_head = send_http1_raw(
            port,
            b"HEAD /users/42?q=hi HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        )
        .await?;
        if !r_head.starts_with("HTTP/1.1 200") || !r_head.ends_with("\r\n\r\n") {
            return Err(format!("unexpected HEAD /users/42 response: {r_head:?}"));
        }

        // 3) Native 405 Method Not Allowed + Allow header
        let r_405 = send_http1_raw(
            port,
            b"POST /users/42 HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )
        .await?;
        if !r_405.starts_with("HTTP/1.1 405") || !r_405.to_ascii_lowercase().contains("allow:") {
            return Err(format!("expected 405 + Allow, got: {r_405:?}"));
        }

        // 4) Native 404 Not Found on unmatched path
        let r_404 = send_http1_raw(
            port,
            b"GET /missing-route HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        )
        .await?;
        if !r_404.starts_with("HTTP/1.1 404") {
            return Err(format!("expected 404, got: {r_404:?}"));
        }

        // 5) POST /form -> read_byte_form + BodyClaimed verification
        let form_body = b"a=hello+world&b=2";
        let form_req = format!(
            "POST /form HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            form_body.len()
        );
        let mut form_wire = form_req.into_bytes();
        form_wire.extend_from_slice(form_body);
        let r_form = send_http1_raw(port, &form_wire).await?;
        if !r_form.starts_with("HTTP/1.1 200") || !r_form.contains("a=hello world,b=2") {
            return Err(format!("unexpected /form response: {r_form:?}"));
        }

        // 6) POST /multipart/stream -> 3 parts with unread part 2 drained cleanly
        let boundary = "BOUNDARY77";
        let mp_body = concat!(
            "--BOUNDARY77\r\n",
            "Content-Disposition: form-data; name=\"note\"\r\n\r\n",
            "hello-mp\r\n",
            "--BOUNDARY77\r\n",
            "Content-Disposition: form-data; name=\"skip_me\"\r\n\r\n",
            "unread-payload-must-drain-cleanly\r\n",
            "--BOUNDARY77\r\n",
            "Content-Disposition: form-data; name=\"upload\"; filename=\"demo.txt\"\r\n",
            "Content-Type: text/plain\r\n\r\n",
            "file-bytes-123\r\n",
            "--BOUNDARY77--\r\n"
        );
        let mp_req = format!(
            "POST /multipart/stream HTTP/1.1\r\nHost: localhost\r\nContent-Type: multipart/form-data; boundary={boundary}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{mp_body}",
            mp_body.len()
        );
        let r_mp = send_http1_raw(port, mp_req.as_bytes()).await?;
        if !r_mp.starts_with("HTTP/1.1 200")
            || !r_mp.contains("note()=hello-mp|skipped:skip_me|upload(demo.txt)=file-bytes-123")
        {
            return Err(format!("unexpected /multipart/stream response: {r_mp:?}"));
        }

        // 7) POST /multipart/accounted -> read_accounted_multipart_into
        let acct_body = concat!(
            "--ACCT99\r\n",
            "Content-Disposition: form-data; name=\"title\"\r\n\r\n",
            "report\r\n",
            "--ACCT99\r\n",
            "Content-Disposition: form-data; name=\"author\"\r\n\r\n",
            "ada\r\n",
            "--ACCT99--\r\n"
        );
        let acct_req = format!(
            "POST /multipart/accounted HTTP/1.1\r\nHost: localhost\r\nContent-Type: multipart/form-data; boundary=ACCT99\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{acct_body}",
            acct_body.len()
        );
        let r_acct = send_http1_raw(port, acct_req.as_bytes()).await?;
        if !r_acct.starts_with("HTTP/1.1 200") || !r_acct.contains("title=report,author=ada") {
            return Err(format!("unexpected /multipart/accounted response: {r_acct:?}"));
        }

        // 8) GET /sse with Last-Event-ID cursor + 2 streamed SSE frames
        let r_sse = send_http1_raw(
            port,
            b"GET /sse HTTP/1.1\r\nHost: localhost\r\nLast-Event-ID: cur-7\r\nConnection: close\r\n\r\n",
        )
        .await?;
        if !r_sse.starts_with("HTTP/1.1 200")
            || !r_sse.contains("event: resume\nid: cur-7\ndata: first\n\n")
            || !r_sse.contains("event: done\nid: cur-8\ndata: alpha\ndata: beta\n\n")
        {
            return Err(format!("unexpected /sse response: {r_sse:?}"));
        }

        // 9) RFC 9110 File Range: 200, 206, 416, If-Range mismatch -> 200, 304, HEAD
        let r_file_200 = send_http1_raw(
            port,
            b"GET /file HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        )
        .await?;
        if !r_file_200.starts_with("HTTP/1.1 200")
            || !r_file_200.to_ascii_lowercase().contains("accept-ranges: bytes")
            || !r_file_200.ends_with("\r\n\r\n0123456789abcdefghij")
        {
            return Err(format!("unexpected /file 200: {r_file_200:?}"));
        }

        let r_file_206 = send_http1_raw(
            port,
            b"GET /file HTTP/1.1\r\nHost: localhost\r\nRange: bytes=0-4\r\nConnection: close\r\n\r\n",
        )
        .await?;
        if !r_file_206.starts_with("HTTP/1.1 206")
            || !r_file_206
                .to_ascii_lowercase()
                .contains("content-range: bytes 0-4/20")
            || !r_file_206.ends_with("\r\n\r\n01234")
        {
            return Err(format!("unexpected /file 206: {r_file_206:?}"));
        }

        let r_file_416 = send_http1_raw(
            port,
            b"GET /file HTTP/1.1\r\nHost: localhost\r\nRange: bytes=999-1000\r\nConnection: close\r\n\r\n",
        )
        .await?;
        if !r_file_416.starts_with("HTTP/1.1 416")
            || !r_file_416
                .to_ascii_lowercase()
                .contains("content-range: bytes */20")
        {
            return Err(format!("unexpected /file 416: {r_file_416:?}"));
        }

        let r_if_range_miss = send_http1_raw(
            port,
            b"GET /file HTTP/1.1\r\nHost: localhost\r\nRange: bytes=0-4\r\nIf-Range: \"stale\"\r\nConnection: close\r\n\r\n",
        )
        .await?;
        if !r_if_range_miss.starts_with("HTTP/1.1 200")
            || !r_if_range_miss.ends_with("\r\n\r\n0123456789abcdefghij")
        {
            return Err(format!("expected full 200 on If-Range mismatch, got: {r_if_range_miss:?}"));
        }

        let r_file_304 = send_http1_raw(
            port,
            b"GET /file HTTP/1.1\r\nHost: localhost\r\nIf-None-Match: \"file-v1\"\r\nConnection: close\r\n\r\n",
        )
        .await?;
        if !r_file_304.starts_with("HTTP/1.1 304") {
            return Err(format!("expected 304 on /file If-None-Match, got: {r_file_304:?}"));
        }

        let r_file_head = send_http1_raw(
            port,
            b"HEAD /file HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        )
        .await?;
        if !r_file_head.starts_with("HTTP/1.1 200") || !r_file_head.ends_with("\r\n\r\n") {
            return Err(format!("expected empty HEAD /file response, got: {r_file_head:?}"));
        }
        Ok(())
    });

    // Graceful shutdown & full regional reclamation verification
    let down_sig = Box::new(WaitSignal::new());
    let down_ptr = core::ptr::from_ref(&*down_sig).cast_mut().cast::<c_void>();
    unsafe { asgi_host_request_shutdown(host) };
    let poll_down = unsafe { asgi_host_poll_shutdown(host, down_ptr, notify_signal) };
    if poll_down == AsgiStatus::Pending.as_i32() {
        let _ = down_sig.wait_timeout(Duration::from_secs(5));
        let _ = unsafe { asgi_host_poll_shutdown(host, down_ptr, notify_signal) };
    }
    unsafe {
        asgi_host_destroy(host);
        asgi_tokio_runtime_destroy(rt);
    }
    let _ = std::fs::remove_file(&temp_path);

    test_res?;
    if !app_state.body_claimed_verified.load(Ordering::Acquire) {
        return Err("expected BodyClaimed mutual exclusion after read_form".into());
    }
    if !seg_dropped.load(Ordering::Acquire) {
        return Err("expected FakeMojoSegment drop on runtime destroy".into());
    }
    Ok(())
}
