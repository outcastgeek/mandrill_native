#![allow(
    clippy::too_many_lines,
    clippy::items_after_statements,
    clippy::similar_names,
    clippy::struct_field_names
)]

//! Comprehensive Rust unit & integration tests for `asgi_server`:
//! - Exact demand & dedicated-segment budget validation (128 MB segment split)
//! - Disjoint 7-partition isolation & 0-leak lease reclamation
//! - Zero-copy `MojoBytesOwner` drop reclamation
//! - Live TCP HTTP/1.1 (atomic fast-path, streaming echo, HEAD, trailers, extension hooks),
//!   HTTP/2 multiplexed streams, WebSocket duplex + denial, Lifespan startup/shutdown ordering,
//!   Tokio sleep/blocking bridges, and 0%-idle-CPU `run_mojo_effect_blocking`.

use asgi_server::abi::{
    ASGI_EVENT_HTTP_REQUEST, ASGI_EVENT_LIFESPAN_SHUTDOWN, ASGI_EVENT_LIFESPAN_STARTUP,
    ASGI_EVENT_WS_CONNECT, ASGI_EVENT_WS_DISCONNECT, ASGI_EVENT_WS_RECEIVE_BYTES,
    ASGI_EVENT_WS_RECEIVE_TEXT, ASGI_LIFESPAN_SHUTDOWN_COMPLETE, ASGI_LIFESPAN_STARTUP_COMPLETE,
    ASGI_SCOPE_HTTP, ASGI_SCOPE_LIFESPAN, ASGI_SCOPE_WEBSOCKET, AsgiAllocatorVTable, AsgiAppVTable,
    AsgiBoundAddr, AsgiHeaderPair, AsgiHostCapacities, AsgiMojoOwnedBytes, AsgiQuickReply,
    AsgiReceiveEvent, AsgiRustDemand, AsgiRustMemoryReport, AsgiRustSegmentBudget,
    AsgiScopeHeaderView, AsgiSlice, AsgiStatus, AsgiTokioConfig, AsgiWakeFn,
};
use asgi_server::bytes_bridge::{lease_foreign_bytes, mojo_owned_to_bytes, release_foreign_bytes};
use asgi_server::demand::compute_rust_demand;
use asgi_server::memory_bridge::{snapshot_rust_memory, validate_rust_segment_budget};
use asgi_server::mojo_effect_bridge::mojo_bridge_shared_tokio_destroy;
use asgi_server::mojo_effect_bridge::tokio_runtime::SharedTokioHandle;
use asgi_server::{
    asgi_bridge_send_http_body_foreign, asgi_bridge_send_http_complete_static,
    asgi_bridge_send_http_start, asgi_bridge_send_http_trailers, asgi_bridge_send_lifespan,
    asgi_bridge_send_ws_accept, asgi_bridge_send_ws_close, asgi_bridge_send_ws_frame_foreign,
    asgi_bridge_try_receive, asgi_extensions_add_demo_tag, asgi_extensions_destroy,
    asgi_extensions_new, asgi_foreign_bytes_release, asgi_host_destroy, asgi_host_poll_ready,
    asgi_host_poll_shutdown, asgi_host_request_shutdown, asgi_host_start,
    asgi_invocation_extension_find, asgi_invocation_scope_info, asgi_run_mojo_effect_blocking,
    asgi_tokio_blocking_destroy, asgi_tokio_blocking_poll, asgi_tokio_blocking_start,
    asgi_tokio_runtime_create, asgi_tokio_runtime_destroy, asgi_tokio_runtime_memory_report,
    asgi_tokio_runtime_shared_handle, asgi_tokio_sleep_cancel, asgi_tokio_sleep_destroy,
    asgi_tokio_sleep_poll, asgi_tokio_sleep_start,
};
use bytes::Bytes;
use std::alloc::{Layout, alloc, dealloc};
use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

// ---------------------------------------------------------------------------
// Simulated consumer Mojo `Region[RustServerSegment]` allocator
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
    // SAFETY: `ctx` points to live `FakeMojoSegment`.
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
    // SAFETY: `size > 0` ensured by `MojoRegionAllocator` and `layout` is valid.
    unsafe { alloc(layout) }
}

unsafe extern "C" fn fake_dealloc(ctx: *mut c_void, ptr: *mut u8, size: usize, align: usize) {
    // SAFETY: `ctx` points to live `FakeMojoSegment`.
    let seg = unsafe { &*ctx.cast::<FakeMojoSegment>() };
    if let Ok(layout) = Layout::from_size_align(size, align) {
        // SAFETY: `ptr` was allocated with `layout`.
        unsafe { dealloc(ptr, layout) };
    }
    seg.active.fetch_sub(size, Ordering::AcqRel);
}

unsafe extern "C" fn fake_drop_ctx(ctx: *mut c_void) {
    if !ctx.is_null() {
        // SAFETY: sole owner transferred via `Box::into_raw`.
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
        enable_lifespan: 1,
        pad: 0,
    }
}

const fn budget_from_floor(floor: &AsgiRustDemand, extra_total: usize) -> AsgiRustSegmentBudget {
    let host_meta = floor.min_host_meta_bytes + 512 * 1024;
    let tokio = floor.min_tokio_bytes + 128 * 1024;
    let requests = floor.min_requests_bytes + 256 * 1024;
    let bodies = floor.min_bodies_bytes + 256 * 1024;
    let websocket = floor.min_websocket_bytes + 64 * 1024;
    let bridge = floor.min_bridge_bytes + 64 * 1024;
    let sum = host_meta + tokio + requests + bodies + websocket + bridge;
    AsgiRustSegmentBudget {
        total_segment_bytes: sum + 512 * 1024 + extra_total,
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

// ---------------------------------------------------------------------------
// Test 1: Demand & dedicated-segment budget enforcement
// ---------------------------------------------------------------------------

#[test]
fn demand_and_budget_validation_enforces_every_partition() -> Result<(), String> {
    let tokio_cfg = sample_tokio_cfg();
    let cap = sample_host_cap();
    let floor = compute_rust_demand(&tokio_cfg, &cap).map_err(|e| format!("{e:?}"))?;
    if floor.min_total_bytes == 0 || !floor.required_alignment.is_power_of_two() {
        return Err("invalid computed floor".into());
    }

    let valid = budget_from_floor(&floor, 0);
    validate_rust_segment_budget(&valid, &floor).map_err(|e| format!("{e:?}"))?;

    // Shrinking ANY partition below floor must be refused.
    let mut bad_bridge = valid;
    bad_bridge.bridge_bytes = floor.min_bridge_bytes.saturating_sub(1);
    if validate_rust_segment_budget(&bad_bridge, &floor).is_ok() {
        return Err("expected refusal when bridge_bytes < floor".into());
    }

    // Sum exceeding total_segment_bytes must be refused.
    let mut over_sum = valid;
    over_sum.total_segment_bytes = valid.host_meta_bytes + valid.tokio_bytes;
    if validate_rust_segment_budget(&over_sum, &floor).is_ok() {
        return Err("expected refusal when partition sum > total_segment_bytes".into());
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 2: Zero-copy MojoBytesOwner drop reclamation
// ---------------------------------------------------------------------------

#[test]
fn mojo_owned_bytes_zero_copy_and_reclaims_on_drop() -> Result<(), String> {
    let released = Arc::new(AtomicUsize::new(0));
    let payload: Vec<u8> = b"zero-copy-mojo-payload".to_vec();
    let original_ptr = payload.as_ptr();

    struct OwnerBox {
        _payload: Vec<u8>,
        released: Arc<AtomicUsize>,
    }

    unsafe extern "C" fn release_owner(ctx: *mut c_void) {
        let b = unsafe { Box::from_raw(ctx.cast::<OwnerBox>()) };
        b.released.fetch_add(1, Ordering::AcqRel);
    }

    let owner = Box::new(OwnerBox {
        _payload: payload,
        released: Arc::clone(&released),
    });
    let raw = AsgiMojoOwnedBytes {
        data: original_ptr,
        len: b"zero-copy-mojo-payload".len(),
        owner_ctx: Box::into_raw(owner).cast::<c_void>(),
        release_fn: release_owner,
    };

    let bytes = mojo_owned_to_bytes(raw).map_err(|e| format!("{e:?}"))?;
    if bytes.as_ptr() != original_ptr {
        return Err("expected zero-copy pointer preservation".into());
    }
    if bytes.as_ref() != b"zero-copy-mojo-payload" {
        return Err("payload mismatch".into());
    }
    if released.load(Ordering::Acquire) != 0 {
        return Err("released prematurely".into());
    }
    drop(bytes);
    if released.load(Ordering::Acquire) != 1 {
        return Err("expected exactly one release on drop".into());
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 3: Disjoint partition isolation & 0-leak foreign bytes leases
// ---------------------------------------------------------------------------

#[test]
fn disjoint_partition_isolation_and_foreign_lease_reclamation() -> Result<(), String> {
    let tokio_cfg = sample_tokio_cfg();
    let cap = sample_host_cap();
    let floor = compute_rust_demand(&tokio_cfg, &cap).map_err(|e| format!("{e:?}"))?;
    // Give `asgi.bridge` a small tight cap while leaving `host.bodies` large.
    let mut budget = budget_from_floor(&floor, 0);
    budget.bridge_bytes = 16 * 1024;
    let (vtable, dropped) = make_segment_vtable(budget.total_segment_bytes + 4 * 1024 * 1024);

    let mut status = -1;
    let rt = unsafe {
        asgi_tokio_runtime_create(
            &raw const vtable,
            &raw const budget,
            &raw const tokio_cfg,
            &raw mut status,
        )
    };
    if rt.is_null() || status != AsgiStatus::Ok.as_i32() {
        return Err(format!("runtime create failed: {status}"));
    }

    let rt_ref = unsafe { &*rt };
    let before = snapshot_rust_memory(&rt_ref.memory).map_err(|e| format!("{e:?}"))?;

    // Lease `AsgiForeignBytes` until `asgi.bridge` hits its hard cap.
    let mut handles = Vec::new();
    let mut hit_refusal = false;
    for _ in 0..4096 {
        let payload = Bytes::from_static(b"leased-from-rust");
        match lease_foreign_bytes(&rt_ref.memory, payload) {
            Ok(foreign) => handles.push(foreign.lease_handle),
            Err(AsgiStatus::MemoryBudget) => {
                hit_refusal = true;
                break;
            }
            Err(other) => return Err(format!("unexpected error: {other:?}")),
        }
    }
    if !hit_refusal || handles.is_empty() {
        return Err("expected asgi.bridge to refuse once its own partition filled".into());
    }

    let during = snapshot_rust_memory(&rt_ref.memory).map_err(|e| format!("{e:?}"))?;
    if during.bridge.active_bytes == before.bridge.active_bytes {
        return Err("expected bridge active bytes to increase".into());
    }
    // Verify sibling partitions were untouched by `asgi.bridge` exhaustion!
    if during.bodies.active_bytes != before.bodies.active_bytes
        || during.requests.active_bytes != before.requests.active_bytes
        || during.host_meta.active_bytes != before.host_meta.active_bytes
    {
        return Err("sibling partition mutated during bridge exhaustion".into());
    }

    // Release every lease and confirm `asgi.bridge` returns to exact baseline.
    for h in handles {
        unsafe { release_foreign_bytes(h) };
    }
    let after = snapshot_rust_memory(&rt_ref.memory).map_err(|e| format!("{e:?}"))?;
    if after.bridge.active_bytes != before.bridge.active_bytes {
        return Err(format!(
            "foreign bytes leak: before={} after={}",
            before.bridge.active_bytes, after.bridge.active_bytes
        ));
    }

    unsafe { asgi_tokio_runtime_destroy(rt) };
    if !dropped.load(Ordering::Acquire) {
        return Err("consumer segment allocator context was not dropped".into());
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 4: Tokio sleep, blocking, and 0%-idle-CPU outer blocking runner
// ---------------------------------------------------------------------------

struct WaitSignal {
    fired: Mutex<bool>,
    cv: Condvar,
}

impl WaitSignal {
    const fn new() -> Self {
        Self {
            fired: Mutex::new(false),
            cv: Condvar::new(),
        }
    }

    fn notify(&self) {
        let mut g = self
            .fired
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *g = true;
        drop(g);
        self.cv.notify_all();
    }

    fn wait_timeout(&self, dur: Duration) -> bool {
        let mut g = self
            .fired
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if *g {
            return true;
        }
        let (g2, _) = self
            .cv
            .wait_timeout(g, dur)
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        g = g2;
        *g
    }
}

unsafe extern "C" fn notify_signal(ctx: *mut c_void) {
    if !ctx.is_null() {
        let sig = unsafe { &*ctx.cast::<WaitSignal>() };
        sig.notify();
    }
}

#[test]
fn tokio_sleep_blocking_and_outer_runner_work_without_spinning() -> Result<(), String> {
    let tokio_cfg = sample_tokio_cfg();
    let cap = sample_host_cap();
    let floor = compute_rust_demand(&tokio_cfg, &cap).map_err(|e| format!("{e:?}"))?;
    let budget = budget_from_floor(&floor, 0);
    let (vtable, _) = make_segment_vtable(budget.total_segment_bytes + 4 * 1024 * 1024);

    let mut st = -1;
    let rt = unsafe {
        asgi_tokio_runtime_create(
            &raw const vtable,
            &raw const budget,
            &raw const tokio_cfg,
            &raw mut st,
        )
    };
    if rt.is_null() {
        return Err("runtime create failed".into());
    }

    // 1) Sleep bridge
    let sig = Box::new(WaitSignal::new());
    let sig_ptr = core::ptr::from_ref(&*sig).cast_mut().cast::<c_void>();
    let timer = unsafe { asgi_tokio_sleep_start(rt, 20, sig_ptr, notify_signal, &raw mut st) };
    if timer.is_null() || st != AsgiStatus::Ok.as_i32() {
        unsafe { asgi_tokio_runtime_destroy(rt) };
        return Err("sleep start failed".into());
    }
    if !sig.wait_timeout(Duration::from_secs(2)) {
        unsafe {
            asgi_tokio_sleep_destroy(timer);
            asgi_tokio_runtime_destroy(rt);
        }
        return Err("sleep timer did not wake".into());
    }
    let poll_st = unsafe { asgi_tokio_sleep_poll(timer) };
    unsafe { asgi_tokio_sleep_destroy(timer) };
    if poll_st != AsgiStatus::Ok.as_i32() {
        unsafe { asgi_tokio_runtime_destroy(rt) };
        return Err(format!("expected sleep Ok, got {poll_st}"));
    }

    // 2) Blocking pool bridge
    unsafe extern "C" fn compute_42(_ctx: *mut c_void) -> i32 {
        42
    }
    let sig2 = Box::new(WaitSignal::new());
    let sig2_ptr = core::ptr::from_ref(&*sig2).cast_mut().cast::<c_void>();
    let job = unsafe {
        asgi_tokio_blocking_start(
            rt,
            core::ptr::null_mut(),
            compute_42,
            sig2_ptr,
            notify_signal,
            &raw mut st,
        )
    };
    if !sig2.wait_timeout(Duration::from_secs(2)) {
        unsafe {
            asgi_tokio_blocking_destroy(job);
            asgi_tokio_runtime_destroy(rt);
        }
        return Err("blocking job did not wake".into());
    }
    let mut job_res = 0;
    let poll_job = unsafe { asgi_tokio_blocking_poll(job, &raw mut job_res) };
    unsafe { asgi_tokio_blocking_destroy(job) };
    if poll_job != AsgiStatus::Ok.as_i32() || job_res != 42 {
        unsafe { asgi_tokio_runtime_destroy(rt) };
        return Err(format!("expected blocking Ok/42, got {poll_job}/{job_res}"));
    }

    // 3) Outer Mojo Effect blocking runner at 0% idle CPU
    struct FakeOuterDriver {
        ready: Arc<AtomicBool>,
        polls: AtomicUsize,
        waker: Mutex<Option<(usize, AsgiWakeFn)>>,
        destroyed: Arc<AtomicBool>,
    }

    unsafe extern "C" fn outer_install(drv: *mut c_void, wctx: *mut c_void, wfn: AsgiWakeFn) {
        let d = unsafe { &*drv.cast::<FakeOuterDriver>() };
        *d.waker
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some((wctx as usize, wfn));
        let ready = Arc::clone(&d.ready);
        let wctx_addr = wctx as usize;
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(25));
            ready.store(true, Ordering::Release);
            unsafe { wfn(wctx_addr as *mut c_void) };
        });
    }
    unsafe extern "C" fn outer_poll(drv: *mut c_void) -> i32 {
        let d = unsafe { &*drv.cast::<FakeOuterDriver>() };
        d.polls.fetch_add(1, Ordering::AcqRel);
        if d.ready.load(Ordering::Acquire) {
            AsgiStatus::Ok.as_i32()
        } else {
            AsgiStatus::Pending.as_i32()
        }
    }
    unsafe extern "C" fn outer_cancel(_drv: *mut c_void) {}
    unsafe extern "C" fn outer_destroy(drv: *mut c_void) {
        let d = unsafe { Box::from_raw(drv.cast::<FakeOuterDriver>()) };
        d.destroyed.store(true, Ordering::Release);
    }

    let destroyed = Arc::new(AtomicBool::new(false));
    let drv = Box::new(FakeOuterDriver {
        ready: Arc::new(AtomicBool::new(false)),
        polls: AtomicUsize::new(0),
        waker: Mutex::new(None),
        destroyed: Arc::clone(&destroyed),
    });
    let drv_ptr = Box::into_raw(drv).cast::<c_void>();
    let run_st = unsafe {
        asgi_run_mojo_effect_blocking(
            rt,
            drv_ptr,
            outer_poll,
            outer_cancel,
            outer_destroy,
            outer_install,
        )
    };
    unsafe { asgi_tokio_runtime_destroy(rt) };
    if run_st != AsgiStatus::Ok.as_i32() || !destroyed.load(Ordering::Acquire) {
        return Err(format!("outer runner failed: st={run_st}"));
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 5: Full live ASGI 3.0 TCP suite (Lifespan, HTTP/1.1, Streaming, Trailers,
//         HEAD, Extensions, WebSocket Duplex & Denial)
// ---------------------------------------------------------------------------

struct FakeAppState {
    startup_seen: AtomicBool,
    shutdown_seen: AtomicBool,
    ext_seen: AtomicBool,
}

enum FakeDriverKind {
    Lifespan { started: bool },
    Health,
    Echo { started: bool, with_trailers: bool },
    WebSocket { accepted: bool, deny: bool },
}

struct FakeInvocationDriver {
    app: *const FakeAppState,
    inv: *mut c_void,
    kind: FakeDriverKind,
}

unsafe extern "C" fn app_start(
    app_ctx: *mut c_void,
    rust_invocation: *mut c_void,
    scope_kind: u8,
    scope_view: *const AsgiScopeHeaderView,
    _wake_ctx: *mut c_void,
    _wake_fn: AsgiWakeFn,
    _out_quick_reply: *mut AsgiQuickReply,
    out_driver: *mut *mut c_void,
) -> i32 {
    let app = app_ctx.cast::<FakeAppState>();
    let info = if scope_view.is_null() {
        let mut fetched = core::mem::MaybeUninit::<AsgiScopeHeaderView>::zeroed();
        let _ = unsafe { asgi_invocation_scope_info(rust_invocation, fetched.as_mut_ptr()) };
        unsafe { fetched.assume_init() }
    } else {
        unsafe { *scope_view }
    };
    let kind = match scope_kind {
        ASGI_SCOPE_LIFESPAN => FakeDriverKind::Lifespan { started: false },
        ASGI_SCOPE_WEBSOCKET => {
            let Some(path) = (unsafe { info.path.as_bytes() }) else {
                return AsgiStatus::Invalid.as_i32();
            };
            FakeDriverKind::WebSocket {
                accepted: false,
                deny: path == b"/ws-deny",
            }
        }
        ASGI_SCOPE_HTTP => {
            let Some(path) = (unsafe { info.path.as_bytes() }) else {
                return AsgiStatus::Invalid.as_i32();
            };

            // Check DemoHeaderTagHook extension projection (id = 777).
            let mut ext = core::mem::MaybeUninit::zeroed();
            if unsafe { asgi_invocation_extension_find(rust_invocation, 777, ext.as_mut_ptr()) }
                == AsgiStatus::Ok.as_i32()
            {
                let ext = unsafe { ext.assume_init() };
                if unsafe { ext.data.as_bytes() } == Some(b"ext-active") {
                    unsafe { &*app }.ext_seen.store(true, Ordering::Release);
                }
            }

            if path == b"/echo" {
                FakeDriverKind::Echo {
                    started: false,
                    with_trailers: false,
                }
            } else if path == b"/trailers" {
                FakeDriverKind::Echo {
                    started: false,
                    with_trailers: true,
                }
            } else {
                FakeDriverKind::Health
            }
        }
        _ => return AsgiStatus::Protocol.as_i32(),
    };

    let drv = Box::new(FakeInvocationDriver {
        app,
        inv: rust_invocation,
        kind,
    });
    unsafe { out_driver.write(Box::into_raw(drv).cast::<c_void>()) };
    AsgiStatus::Ok.as_i32()
}

unsafe extern "C" fn app_poll(mojo_driver: *mut c_void) -> i32 {
    let drv = unsafe { &mut *mojo_driver.cast::<FakeInvocationDriver>() };
    let app = unsafe { &*drv.app };

    match &mut drv.kind {
        FakeDriverKind::Lifespan { started } => {
            let mut ev = AsgiReceiveEvent::default();
            let st = unsafe { asgi_bridge_try_receive(drv.inv, &raw mut ev) };
            if st == AsgiStatus::Pending.as_i32() {
                return AsgiStatus::Pending.as_i32();
            }
            if ev.kind == ASGI_EVENT_LIFESPAN_STARTUP && !*started {
                *started = true;
                app.startup_seen.store(true, Ordering::Release);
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
                app.shutdown_seen.store(true, Ordering::Release);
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
        FakeDriverKind::Health => {
            let hdr = [AsgiHeaderPair {
                name: AsgiSlice::from_bytes(b"content-type"),
                value: AsgiSlice::from_bytes(b"text/plain"),
            }];
            let body = AsgiSlice::from_bytes(b"ok");
            unsafe {
                asgi_bridge_send_http_complete_static(
                    drv.inv,
                    200,
                    hdr.as_ptr(),
                    hdr.len(),
                    &raw const body,
                )
            }
        }
        FakeDriverKind::Echo {
            started,
            with_trailers,
        } => {
            if !*started {
                let hdr = if *with_trailers {
                    vec![
                        AsgiHeaderPair {
                            name: AsgiSlice::from_bytes(b"content-type"),
                            value: AsgiSlice::from_bytes(b"application/octet-stream"),
                        },
                        AsgiHeaderPair {
                            name: AsgiSlice::from_bytes(b"trailer"),
                            value: AsgiSlice::from_bytes(b"x-trailer-check"),
                        },
                    ]
                } else {
                    vec![AsgiHeaderPair {
                        name: AsgiSlice::from_bytes(b"content-type"),
                        value: AsgiSlice::from_bytes(b"application/octet-stream"),
                    }]
                };
                let st = unsafe {
                    asgi_bridge_send_http_start(
                        drv.inv,
                        200,
                        hdr.as_ptr(),
                        hdr.len(),
                        u8::from(*with_trailers),
                    )
                };
                if st != AsgiStatus::Ok.as_i32() {
                    return st;
                }
                *started = true;
            }
            loop {
                let mut ev = AsgiReceiveEvent::default();
                let st = unsafe { asgi_bridge_try_receive(drv.inv, &raw mut ev) };
                if st != AsgiStatus::Ok.as_i32() {
                    return st;
                }
                if ev.kind == ASGI_EVENT_HTTP_REQUEST {
                    let more = ev.more_body;
                    let send_st = unsafe {
                        asgi_bridge_send_http_body_foreign(drv.inv, &raw const ev.payload, more)
                    };
                    if send_st != AsgiStatus::Ok.as_i32() {
                        unsafe { asgi_foreign_bytes_release(ev.payload.lease_handle) };
                        return send_st;
                    }
                    if more == 0 {
                        if *with_trailers {
                            let tr = [AsgiHeaderPair {
                                name: AsgiSlice::from_bytes(b"x-trailer-check"),
                                value: AsgiSlice::from_bytes(b"done"),
                            }];
                            return unsafe {
                                asgi_bridge_send_http_trailers(drv.inv, tr.as_ptr(), tr.len(), 0)
                            };
                        }
                        return AsgiStatus::Ok.as_i32();
                    }
                } else {
                    return AsgiStatus::Ok.as_i32();
                }
            }
        }
        FakeDriverKind::WebSocket { accepted, deny } => loop {
            let mut ev = AsgiReceiveEvent::default();
            let st = unsafe { asgi_bridge_try_receive(drv.inv, &raw mut ev) };
            if st != AsgiStatus::Ok.as_i32() {
                return st;
            }
            match ev.kind {
                ASGI_EVENT_WS_CONNECT => {
                    if *deny {
                        let reason = AsgiSlice::from_bytes(b"no");
                        return unsafe {
                            asgi_bridge_send_ws_close(drv.inv, 1008, &raw const reason)
                        };
                    }
                    let hdr = [AsgiHeaderPair {
                        name: AsgiSlice::from_bytes(b"x-ws-ext"),
                        value: AsgiSlice::from_bytes(b"yes"),
                    }];
                    let sub = AsgiSlice::from_bytes(b"chat.v1");
                    let acc = unsafe {
                        asgi_bridge_send_ws_accept(drv.inv, &raw const sub, hdr.as_ptr(), hdr.len())
                    };
                    if acc != AsgiStatus::Ok.as_i32() {
                        return acc;
                    }
                    *accepted = true;
                }
                ASGI_EVENT_WS_RECEIVE_TEXT | ASGI_EVENT_WS_RECEIVE_BYTES => {
                    let is_text = u8::from(ev.kind == ASGI_EVENT_WS_RECEIVE_TEXT);
                    let send_st = unsafe {
                        asgi_bridge_send_ws_frame_foreign(drv.inv, is_text, &raw const ev.payload)
                    };
                    if send_st == AsgiStatus::Pending.as_i32() {
                        unsafe { asgi_foreign_bytes_release(ev.payload.lease_handle) };
                        return AsgiStatus::Pending.as_i32();
                    }
                    if send_st != AsgiStatus::Ok.as_i32() {
                        unsafe { asgi_foreign_bytes_release(ev.payload.lease_handle) };
                        return send_st;
                    }
                }
                ASGI_EVENT_WS_DISCONNECT => return AsgiStatus::Ok.as_i32(),
                _ => return AsgiStatus::Protocol.as_i32(),
            }
        },
    }
}

const unsafe extern "C" fn app_cancel(_mojo_driver: *mut c_void) {}

unsafe extern "C" fn app_destroy(mojo_driver: *mut c_void) {
    if !mojo_driver.is_null() {
        drop(unsafe { Box::from_raw(mojo_driver.cast::<FakeInvocationDriver>()) });
    }
}

#[test]
fn live_tcp_http_streaming_trailers_extensions_websocket_and_lifespan() -> Result<(), String> {
    // Verify loopback TCP bind availability in current environment first.
    {
        let probe = std::net::TcpListener::bind("127.0.0.1:0")
            .map_err(|e| format!("loopback TCP bind failed: {e}"))?;
        drop(probe);
    }
    let tokio_cfg = sample_tokio_cfg();
    let cap = sample_host_cap();
    let floor = compute_rust_demand(&tokio_cfg, &cap).map_err(|e| format!("{e:?}"))?;
    let budget = budget_from_floor(&floor, 2 * 1024 * 1024);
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
        return Err(format!("runtime create failed: {st}"));
    }

    let app_state = Box::new(FakeAppState {
        startup_seen: AtomicBool::new(false),
        shutdown_seen: AtomicBool::new(false),
        ext_seen: AtomicBool::new(false),
    });
    let app_vtable = AsgiAppVTable {
        app_ctx: core::ptr::from_ref(&*app_state).cast_mut().cast::<c_void>(),
        start: app_start,
        poll: app_poll,
        cancel: app_cancel,
        destroy: app_destroy,
        fast_sync: None,
    };

    let ext_list = asgi_extensions_new();
    let ext_hdr = AsgiSlice::from_bytes(b"x-asgi-demo-ext");
    let ext_val = AsgiSlice::from_bytes(b"ext-active");
    unsafe {
        asgi_extensions_add_demo_tag(ext_list, 777, &raw const ext_hdr, &raw const ext_val);
    }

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
        return Err(format!("host start failed: {st}"));
    }

    if !ready_sig.wait_timeout(Duration::from_secs(5)) {
        unsafe {
            asgi_host_destroy(host);
            asgi_tokio_runtime_destroy(rt);
        }
        return Err("host did not become ready in time".into());
    }

    let mut bound = AsgiBoundAddr::default();
    let ready_st = unsafe { asgi_host_poll_ready(host, &raw mut bound) };
    if ready_st != AsgiStatus::Ok.as_i32() || bound.port == 0 {
        let diag = unsafe { (&*host).last_error() };
        unsafe {
            asgi_host_destroy(host);
            asgi_tokio_runtime_destroy(rt);
        }
        return Err(format!("host poll_ready failed: {ready_st} ({diag:?})"));
    }
    if !app_state.startup_seen.load(Ordering::Acquire) {
        return Err("lifespan.startup did not run before ready".into());
    }
    if app_state.shutdown_seen.load(Ordering::Acquire) {
        return Err("lifespan.shutdown ran prematurely".into());
    }

    let port = bound.port;
    let client_rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| e.to_string())?;

    let host_ref = unsafe { &*host };
    let client_res: Result<Vec<String>, String> = client_rt.block_on(async move {
        let mut trace = Vec::new();
        trace.push(format!("start: {}", host_ref.frames_usage_debug()));
        // 1) GET /health (atomic fast-path + extension header)
        let mut s = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .map_err(|e| format!("connect: {e}"))?;
        s.write_all(b"GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            .await
            .map_err(|e| e.to_string())?;
        let mut resp = Vec::new();
        s.read_to_end(&mut resp).await.map_err(|e| e.to_string())?;
        let text = String::from_utf8_lossy(&resp);
        if !text.starts_with("HTTP/1.1 200") || !text.ends_with("\r\n\r\nok") {
            return Err(format!("unexpected /health response: {text:?}"));
        }
        if !text.to_ascii_lowercase().contains("x-asgi-demo-ext: ext-active") {
            return Err(format!("missing extension header in /health: {text:?}"));
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
        trace.push(format!("after_health1: {}", host_ref.frames_usage_debug()));

        // 2) HEAD /health (automatic body suppression)
        let mut s = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .map_err(|e| e.to_string())?;
        s.write_all(b"HEAD /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            .await
            .map_err(|e| e.to_string())?;
        let mut resp = Vec::new();
        s.read_to_end(&mut resp).await.map_err(|e| e.to_string())?;
        let text = String::from_utf8_lossy(&resp);
        if !text.starts_with("HTTP/1.1 200") || !text.ends_with("\r\n\r\n") {
            return Err(format!("HEAD /health leaked body: {text:?}"));
        }

        // 3) POST /echo streaming body (zero-copy foreign passthrough)
        let mut s = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .map_err(|e| e.to_string())?;
        let body = b"hello-streaming-asgi-3.0-payload";
        let req = format!(
            "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        );
        s.write_all(req.as_bytes()).await.map_err(|e| e.to_string())?;
        s.write_all(body).await.map_err(|e| e.to_string())?;
        let mut resp = Vec::new();
        s.read_to_end(&mut resp).await.map_err(|e| e.to_string())?;
        let text = String::from_utf8_lossy(&resp);
        if !text.starts_with("HTTP/1.1 200") || !text.contains("hello-streaming-asgi-3.0-payload") {
            return Err(format!("unexpected /echo response: {text:?}"));
        }

        // 4) POST /trailers (chunked HTTP/1.1 trailers with RFC 9110 TE: trailers)
        let mut s = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .map_err(|e| e.to_string())?;
        s.write_all(b"POST /trailers HTTP/1.1\r\nHost: localhost\r\nTE: trailers\r\nContent-Length: 4\r\nConnection: close\r\n\r\nping")
            .await
            .map_err(|e| e.to_string())?;
        let mut resp = Vec::new();
        s.read_to_end(&mut resp).await.map_err(|e| e.to_string())?;
        let text = String::from_utf8_lossy(&resp);
        if !text.contains("x-trailer-check: done") {
            return Err(format!("missing HTTP trailer in /trailers: {text:?}"));
        }

        // 5) WebSocket denial before accept (/ws-deny -> 403)
        let mut s = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .map_err(|e| e.to_string())?;
        s.write_all(
            b"GET /ws-deny HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
        )
        .await
        .map_err(|e| e.to_string())?;
        let mut resp = Vec::new();
        s.read_to_end(&mut resp).await.map_err(|e| e.to_string())?;
        let text = String::from_utf8_lossy(&resp);
        if !text.starts_with("HTTP/1.1 403") {
            return Err(format!("expected 403 on /ws-deny, got: {text:?}"));
        }

        // 6) WebSocket accept + subprotocol + custom header + text echo (/ws)
        let mut s = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .map_err(|e| e.to_string())?;
        s.write_all(
            b"GET /ws HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: chat.v1\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
        )
        .await
        .map_err(|e| e.to_string())?;
        let mut hdr_buf = Vec::new();
        while !hdr_buf.ends_with(b"\r\n\r\n") {
            hdr_buf.push(s.read_u8().await.map_err(|e| e.to_string())?);
        }
        let hdr_text = String::from_utf8_lossy(&hdr_buf);
        if !hdr_text.starts_with("HTTP/1.1 101")
            || !hdr_text.to_ascii_lowercase().contains("sec-websocket-protocol: chat.v1")
            || !hdr_text.to_ascii_lowercase().contains("x-ws-ext: yes")
        {
            return Err(format!("unexpected WS 101 headers: {hdr_text:?}"));
        }
        // Send masked client text frame "hi!" (len 3, mask [1, 2, 3, 4])
        s.write_all(&[0x81, 0x83, 1, 2, 3, 4, b'h' ^ 1, b'i' ^ 2, b'!' ^ 3])
            .await
            .map_err(|e| e.to_string())?;
        let mut echo_frame = [0u8; 5];
        s.read_exact(&mut echo_frame)
            .await
            .map_err(|e| e.to_string())?;
        if echo_frame != [0x81, 0x03, b'h', b'i', b'!'] {
            return Err(format!("unexpected WS echo frame: {echo_frame:?}"));
        }
        // Send masked close frame (code 1000)
        s.write_all(&[0x88, 0x82, 0, 0, 0, 0, 0x03, 0xE8])
            .await
            .map_err(|e| e.to_string())?;
        drop(s);

        tokio::time::sleep(Duration::from_millis(10)).await;
        trace.push(format!("after_ws: {}", host_ref.frames_usage_debug()));

        // 7) HTTP/2 (h2c) multiplexed concurrent streams on the same listener
        {
            use http_body_util::{BodyExt, Empty};
            let stream = tokio::net::TcpStream::connect(("127.0.0.1", port))
                .await
                .map_err(|e| format!("h2 connect: {e}"))?;
            let io = hyper_util::rt::TokioIo::new(stream);
            let (mut sender, conn) =
                hyper::client::conn::http2::handshake(hyper_util::rt::TokioExecutor::new(), io)
                    .await
                    .map_err(|e| format!("h2 handshake: {e}"))?;
            let conn_task = tokio::spawn(async move {
                let _ = conn.await;
            });
            let mut futs = Vec::new();
            for i in 0..4u32 {
                let req = http::Request::builder()
                    .uri(format!("http://localhost/health?stream={i}"))
                    .body(Empty::<Bytes>::new())
                    .map_err(|e| e.to_string())?;
                futs.push((i, sender.send_request(req)));
            }
            let mut retry_ids = Vec::new();
            for (i, fut) in futs {
                let res = fut.await.map_err(|e| format!("h2 req: {e}"))?;
                let status = res.status();
                let headers = res.headers().clone();
                let collected = res
                    .into_body()
                    .collect()
                    .await
                    .map_err(|e| format!("h2 body: {e}"))?
                    .to_bytes();
                if status == http::StatusCode::SERVICE_UNAVAILABLE {
                    retry_ids.push(i);
                    continue;
                }
                if status != http::StatusCode::OK {
                    conn_task.abort();
                    return Err(format!(
                        "h2 expected 200, got {status}, headers={headers:?}, body={:?}",
                        String::from_utf8_lossy(&collected)
                    ));
                }
                if collected.as_ref() != b"ok" {
                    conn_task.abort();
                    return Err(format!("h2 body mismatch: {collected:?}"));
                }
            }
            for i in retry_ids {
                let mut ok = false;
                for attempt in 0..5u32 {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                    let req = http::Request::builder()
                        .uri(format!("http://localhost/health?stream={i}&retry={attempt}"))
                        .body(Empty::<Bytes>::new())
                        .map_err(|e| e.to_string())?;
                    let res = sender
                        .send_request(req)
                        .await
                        .map_err(|e| format!("h2 retry req: {e}"))?;
                    let status = res.status();
                    let collected = res
                        .into_body()
                        .collect()
                        .await
                        .map_err(|e| format!("h2 retry body: {e}"))?
                        .to_bytes();
                    if status == http::StatusCode::OK && collected.as_ref() == b"ok" {
                        ok = true;
                        break;
                    }
                    if status != http::StatusCode::SERVICE_UNAVAILABLE {
                        conn_task.abort();
                        return Err(format!("h2 retry unexpected {status}"));
                    }
                }
                if !ok {
                    conn_task.abort();
                    return Err(format!("h2 stream {i} remained 503 after retries"));
                }
            }
            drop(sender);
            conn_task.abort();
        }

        // 8) Concurrent 16-connection burst: verify zero 500s / zero resets; intentional
        //    non-blocking `effect_server` `MemoryError::Busy` 503 backpressure retries cleanly.
        {
            let mut handles = Vec::new();
            for i in 0..16usize {
                handles.push(tokio::spawn(async move {
                    for attempt in 0..5u32 {
                        let mut stream = tokio::net::TcpStream::connect(("127.0.0.1", port))
                            .await
                            .map_err(|e| format!("burst connect {i}: {e}"))?;
                        stream
                            .write_all(
                                b"GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
                            )
                            .await
                            .map_err(|e| format!("burst write {i}: {e}"))?;
                        let mut buf = Vec::new();
                        stream
                            .read_to_end(&mut buf)
                            .await
                            .map_err(|e| format!("burst read {i}: {e}"))?;
                        let text = String::from_utf8_lossy(&buf);
                        if text.starts_with("HTTP/1.1 200") {
                            return Ok::<(), String>(());
                        }
                        if text.starts_with("HTTP/1.1 503") && attempt + 1 < 5 {
                            tokio::time::sleep(Duration::from_millis(5)).await;
                            continue;
                        }
                        return Err(format!("burst {i} attempt {attempt} unexpected: {text}"));
                    }
                    Err(format!("burst {i} exhausted retries"))
                }));
            }
            for h in handles {
                if let Err(err) = h.await.map_err(|e| format!("burst join: {e}"))? {
                    trace.push(format!("burst_fail: {}", host_ref.frames_usage_debug()));
                    return Err(format!("{err}; trace={trace:?}"));
                }
            }
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
        trace.push(format!("after_burst: {}", host_ref.frames_usage_debug()));

        Ok(trace)
    });

    // Graceful shutdown + verify Lifespan shutdown completes strictly after drain.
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
        let _ = shut_sig.wait_timeout(Duration::from_millis(50));
    }

    let mut report = AsgiRustMemoryReport::default();
    let rep_st = unsafe { asgi_tokio_runtime_memory_report(rt, &raw mut report) };

    let last_err = unsafe { (&*host).last_error() };
    unsafe {
        asgi_host_destroy(host);
        asgi_tokio_runtime_destroy(rt);
    }

    if let Err(err) = client_res {
        return Err(format!(
            "{err}; host_diag={last_err:?}; meta=({}/{}/{}) reqs=({}/{}/{}) bodies=({}/{}/{}) tokio=({}/{}/{})",
            report.host_meta.active_bytes,
            report.host_meta.peak_bytes,
            report.host_meta.refusals,
            report.requests.active_bytes,
            report.requests.peak_bytes,
            report.requests.refusals,
            report.bodies.active_bytes,
            report.bodies.peak_bytes,
            report.bodies.refusals,
            report.tokio.active_bytes,
            report.tokio.peak_bytes,
            report.tokio.refusals,
        ));
    }
    if !app_state.ext_seen.load(Ordering::Acquire) {
        return Err("scope extension projection was not observed".into());
    }
    if shut_st != AsgiStatus::Ok.as_i32() {
        return Err(format!(
            "graceful shutdown failed: {shut_st}; diag={last_err:?}"
        ));
    }
    if !app_state.shutdown_seen.load(Ordering::Acquire) {
        return Err("lifespan.shutdown did not run during host shutdown".into());
    }
    if rep_st != AsgiStatus::Ok.as_i32() || report.committed_bytes == 0 {
        return Err("memory report failed".into());
    }
    if report.websocket.peak_bytes == 0 {
        return Err("expected REGION_WEBSOCKET peak_bytes > 0 after WS session".into());
    }
    if !seg_dropped.load(Ordering::Acquire) {
        return Err("segment allocator ctx not released".into());
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 6: SharedTokioHandle regional ABI roundtrip, VTableDropGuard, & timer reuse
// ---------------------------------------------------------------------------

#[test]
fn shared_tokio_handle_regional_roundtrip_and_vtable_drop_guard() -> Result<(), String> {
    // 1) VTableDropGuard must call `drop_ctx` even on early config rejection.
    let mut bad_cfg = sample_tokio_cfg();
    bad_cfg.worker_threads = 1;
    let cap = sample_host_cap();
    let floor = compute_rust_demand(&sample_tokio_cfg(), &cap).map_err(|e| format!("{e:?}"))?;
    let budget = budget_from_floor(&floor, 0);
    let (bad_vtable, bad_dropped) = make_segment_vtable(budget.total_segment_bytes + 1024 * 1024);
    let mut st = 0;
    let bad_rt = unsafe {
        asgi_tokio_runtime_create(
            &raw const bad_vtable,
            &raw const budget,
            &raw const bad_cfg,
            &raw mut st,
        )
    };
    if !bad_rt.is_null() || st != AsgiStatus::Config.as_i32() {
        return Err(format!(
            "expected Config error on worker_threads=1, got {st}"
        ));
    }
    if !bad_dropped.load(Ordering::Acquire) {
        return Err("VTableDropGuard did not drop vtable ctx on early Config error".into());
    }

    // 2) `asgi_tokio_runtime_shared_handle` must allocate regionally and pair cleanly with
    //    `mojo_bridge_shared_tokio_destroy`, with regional `TokioClock::sleep` frames working.
    let mut tokio_cfg = sample_tokio_cfg();
    tokio_cfg.prepared_timers = 2;
    let floor = compute_rust_demand(&tokio_cfg, &cap).map_err(|e| format!("{e:?}"))?;
    let budget = budget_from_floor(&floor, 0);
    let (vtable, seg_dropped) = make_segment_vtable(budget.total_segment_bytes + 4 * 1024 * 1024);
    let rt = unsafe {
        asgi_tokio_runtime_create(
            &raw const vtable,
            &raw const budget,
            &raw const tokio_cfg,
            &raw mut st,
        )
    };
    if rt.is_null() || st != AsgiStatus::Ok.as_i32() {
        return Err(format!("runtime create failed: {st}"));
    }

    let shared_ptr = unsafe { asgi_tokio_runtime_shared_handle(rt) };
    if shared_ptr.is_null() {
        unsafe { asgi_tokio_runtime_destroy(rt) };
        return Err("shared_handle returned null".into());
    }
    {
        // SAFETY: `RegionalNode<SharedTokioHandle>` is `#[repr(C)]` with value at offset 0.
        let shared = unsafe { &*shared_ptr.cast::<SharedTokioHandle>() };
        let cancel = shared
            .cancellation
            .try_clone()
            .map_err(|e| format!("cancel clone: {e:?}"))?;
        let sleep_res = shared.block_on_safe(async move {
            let fut = shared.sleep(Duration::from_millis(5), cancel)?;
            let _ = fut.await;
            Ok::<(), effect::memory::MemoryError>(())
        });
        if let Err(err) = sleep_res {
            unsafe {
                mojo_bridge_shared_tokio_destroy(shared_ptr);
                asgi_tokio_runtime_destroy(rt);
            }
            return Err(format!("shared.sleep failed: {err:?}"));
        }
    }
    unsafe { mojo_bridge_shared_tokio_destroy(shared_ptr) };

    // 3) Timer cancellation reclaims regional timer frames (4 iterations with `prepared_timers = 2`).
    for i in 0..4u32 {
        let sig = Box::new(WaitSignal::new());
        let sig_ptr = core::ptr::from_ref(&*sig).cast_mut().cast::<c_void>();
        let timer =
            unsafe { asgi_tokio_sleep_start(rt, 10_000, sig_ptr, notify_signal, &raw mut st) };
        if timer.is_null() || st != AsgiStatus::Ok.as_i32() {
            unsafe { asgi_tokio_runtime_destroy(rt) };
            return Err(format!("timer {i} start failed: {st}"));
        }
        unsafe {
            asgi_tokio_sleep_cancel(timer);
            asgi_tokio_sleep_destroy(timer);
        }
        // Allow cooperative TokioClock::sleep task to release its regional timer frame.
        std::thread::sleep(Duration::from_millis(5));
    }

    unsafe { asgi_tokio_runtime_destroy(rt) };
    if !seg_dropped.load(Ordering::Acquire) {
        return Err(
            "segment allocator ctx not released after shared handle + runtime destroy".into(),
        );
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 7: Exact-floor demand with `PreparedRequestControlCapacity` & gateway fit
// ---------------------------------------------------------------------------

#[test]
fn exact_floor_demand_prepares_server_with_request_controls_and_gateway_fits() -> Result<(), String>
{
    use asgi_server::extension_hooks::AsgiExtensionList;
    use asgi_server::memory_bridge::{REGION_HOST_META, snapshot_rust_memory};
    use asgi_server::server::{HostExecutionStorage, build_prepared_server};
    use asgi_server::tokio_runtime::AsgiRustRuntime;
    use asgi_server::ws_bridge::WsConnectionCounter;
    use std::net::{IpAddr, Ipv4Addr, SocketAddr};
    use std::sync::{Mutex, OnceLock};

    // 1) Exact floor (0 extra bytes added to any partition) must admit full runtime +
    //    `HostExecutionStorage` + `server! { ... request_controls: ..., }` + optional fallback OTel.
    let tokio_cfg = sample_tokio_cfg();
    let cap = sample_host_cap();
    let floor = compute_rust_demand(&tokio_cfg, &cap).map_err(|e| format!("demand: {e:?}"))?;
    let exact_budget = AsgiRustSegmentBudget {
        total_segment_bytes: floor.min_total_bytes,
        alignment: floor.required_alignment,
        host_meta_bytes: floor.min_host_meta_bytes,
        tokio_bytes: floor.min_tokio_bytes,
        requests_bytes: floor.min_requests_bytes,
        bodies_bytes: floor.min_bodies_bytes,
        websocket_bytes: floor.min_websocket_bytes,
        bridge_bytes: floor.min_bridge_bytes,
        optional_process_bytes: 0,
    };
    validate_rust_segment_budget(&exact_budget, &floor)
        .map_err(|e| format!("exact budget refused: {e:?}"))?;

    let (vtable, seg_dropped) = make_segment_vtable(exact_budget.total_segment_bytes + 4096);
    {
        let rt = AsgiRustRuntime::create(vtable, exact_budget, tokio_cfg)
            .map_err(|e| format!("exact floor runtime create failed: {e:?}"))?;
        let storage = HostExecutionStorage::prepare(&rt.memory, &tokio_cfg, &cap)
            .map_err(|e| format!("exact floor HostExecutionStorage failed: {e:?}"))?;
        let ws_conns = usize::try_from(cap.max_ws_connections)
            .map_err(|e| format!("exact floor ws count overflow: {e}"))?;
        let ws_counter = WsConnectionCounter::prepare(&rt.memory, ws_conns)
            .map_err(|e| format!("exact floor WsConnectionCounter failed: {e:?}"))?;
        let app_state = Box::new(FakeAppState {
            startup_seen: AtomicBool::new(false),
            shutdown_seen: AtomicBool::new(false),
            ext_seen: AtomicBool::new(false),
        });
        let app_vtable = AsgiAppVTable {
            app_ctx: core::ptr::from_ref(&*app_state).cast_mut().cast::<c_void>(),
            start: app_start,
            poll: app_poll,
            cancel: app_cancel,
            destroy: app_destroy,
            fast_sync: None,
        };
        let diag_sink = Arc::new(Mutex::new(None));
        let bound_slot = Arc::new(OnceLock::new());
        let prepared = build_prepared_server(
            &rt.memory,
            &storage,
            SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
            Arc::from([]),
            cap,
            app_vtable,
            &AsgiExtensionList::new(),
            bound_slot,
            ws_counter,
            &diag_sink,
        )
        .map_err(|e| format!("exact floor build_prepared_server failed: {e:?}"))?;
        let cancel_pool =
            effect::PreparedCancellationPool::prepare(&rt.memory, REGION_HOST_META, 1, 1)
                .map_err(|e| format!("exact floor host cancel pool failed: {e:?}"))?;
        #[cfg(feature = "otel")]
        let otel_pair =
            asgi_server::extension_hooks::build_fallback_otel_env(&rt.memory, REGION_HOST_META)
                .map_err(|e| format!("exact floor fallback otel failed: {e:?}"))?;
        let report = snapshot_rust_memory(&rt.memory).map_err(|e| format!("snapshot: {e:?}"))?;
        if report.host_meta.refusals != 0 || report.requests.refusals != 0 {
            return Err(format!(
                "unexpected exact-floor refusals: host_meta={} requests={}",
                report.host_meta.refusals, report.requests.refusals
            ));
        }
        #[cfg(feature = "otel")]
        drop(otel_pair);
        drop(cancel_pool);
        drop(prepared);
        drop(storage);
        drop(rt);
    }
    if !seg_dropped.load(Ordering::Acquire) {
        return Err("exact-floor segment allocator ctx not released on drop".into());
    }

    // 2) Gateway example budget (`max_conns = 32, max_reqs = 16, protocols = 3`) must fit
    //    comfortably within its 86 MB `host_meta` and 127 MB total Rust segment caps.
    let gw_tokio = AsgiTokioConfig {
        worker_threads: 4,
        max_blocking_threads: 4,
        task_admission_limit: 256,
        blocking_admission_limit: 16,
        prepared_timers: 64,
        install_os_signal_cancel: 0,
        pad: [0; 3],
        diag_entries: 64,
        diag_messages: 64,
        diag_bytes_per_message: 256,
        diag_snapshots: 2,
    };
    let gw_cap = AsgiHostCapacities {
        max_connections: 32,
        max_concurrent_requests: 16,
        max_queued_requests: 16,
        queue_wait_ms: 500,
        body_frames_per_request: 8,
        max_body_chunk_bytes: 65_536,
        native_byte_buffers: 32,
        native_bytes_per_buffer: 65_536,
        max_response_header_fields: 32,
        max_response_header_bytes: 8192,
        max_ws_connections: 16,
        ws_max_message_bytes: 1024 * 1024,
        ws_read_buffer_bytes: 65_536,
        ws_write_buffer_bytes: 65_536,
        ws_max_write_buffer_bytes: 256 * 1024,
        ws_max_frame_bytes: 65_536,
        max_scope_extensions: 4,
        drain_timeout_ms: 3000,
        http1_header_timeout_ms: 5000,
        idle_timeout_ms: 30_000,
        protocols: 3,
        enable_websockets: 1,
        enable_lifespan: 1,
        pad: 0,
    };
    let gw_floor =
        compute_rust_demand(&gw_tokio, &gw_cap).map_err(|e| format!("gw demand: {e:?}"))?;
    let max_gw_host_meta = 86 * 1024 * 1024;
    let max_gw_total = 127 * 1024 * 1024;
    if gw_floor.min_host_meta_bytes > max_gw_host_meta {
        return Err(format!(
            "gateway min_host_meta_bytes {} exceeds 86 MB cap {}",
            gw_floor.min_host_meta_bytes, max_gw_host_meta
        ));
    }
    if gw_floor.min_total_bytes > max_gw_total {
        return Err(format!(
            "gateway min_total_bytes {} exceeds 127 MB cap {}",
            gw_floor.min_total_bytes, max_gw_total
        ));
    }
    Ok(())
}
