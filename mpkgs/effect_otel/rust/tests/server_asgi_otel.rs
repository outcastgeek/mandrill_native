#![cfg(feature = "server")]
#![allow(
    clippy::too_many_lines,
    clippy::items_after_statements,
    clippy::similar_names
)]

//! End-to-end ASGI `RequestHooks` + `EXT_OTEL_CONTEXT` + `on_exit` integration test.
//!
//! Runs a live `AsgiRustHost` with `OtelAsgiHook` installed via `effect_otel_install_asgi_hook`
//! across BOTH Tier-1 `fast_sync` and Tier-2 async `Effect` paths, verifies W3C `traceparent`
//! & `baggage` propagation, `EXT_OTEL_CONTEXT` header + borrowed `OtelContext` projection,
//! `on_exit` completion observation, in-memory span/log capture, ordered `Logs -> Traces -> Metrics`
//! teardown, and `0` active bytes in BOTH consumer regions!

use asgi_server::abi::{
    ASGI_QUICK_BODY_STATIC, ASGI_SCOPE_HTTP, AsgiAppVTable, AsgiBoundAddr, AsgiExtensionEntry,
    AsgiHostCapacities, AsgiQuickReply, AsgiRustSegmentBudget, AsgiScopeHeaderView, AsgiSlice,
    AsgiStatus, AsgiTokioConfig,
};
use asgi_server::demand::compute_rust_demand;
use asgi_server::{
    asgi_bridge_send_http_complete_static, asgi_extensions_destroy, asgi_extensions_new,
    asgi_host_destroy, asgi_host_poll_ready, asgi_host_poll_shutdown, asgi_host_request_shutdown,
    asgi_host_start, asgi_invocation_extension_find, asgi_tokio_runtime_create,
    asgi_tokio_runtime_destroy,
};
use core::ffi::c_void;
use core::ptr;
use effect_otel_bridge::abi::{
    COtelAsgiStats, COtelCapacity, COtelDemand, COtelExportLimits, COtelInMemoryStats,
    COtelLifecycleReport, COtelSegmentBudget, EXT_OTEL_CONTEXT_ID, OTEL_PROVIDER_IN_MEMORY,
    OTEL_SIGNAL_LOGS, OTEL_SIGNAL_METRICS, OTEL_SIGNAL_TRACES, OTEL_SPAN_LEVEL_INFO,
};
use effect_otel_bridge::asgi::{
    OtelAsgiHookStatsHandle, PROJECTED_OTEL_HEADER_BYTES, effect_otel_asgi_stats,
    effect_otel_asgi_stats_destroy, effect_otel_install_asgi_hook,
};
use effect_otel_bridge::demand::MIN_ASGI_CONTROL_FRAMES;
use effect_otel_bridge::{
    effect_otel_context_baggage_get, effect_otel_create, effect_otel_destroy,
    effect_otel_in_memory_stats, effect_otel_providers_close, effect_otel_query_demand,
};
use mojo_effect_bridge::abi::{BridgeStatus, MojoAllocatorVTable, MojoSlice};
use std::alloc::{Layout, alloc, dealloc};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

struct SegmentTracker {
    budget: usize,
    active_bytes: AtomicUsize,
    active_slabs: AtomicUsize,
    dropped: AtomicBool,
}

unsafe extern "C" fn seg_alloc(
    ctx: *mut c_void,
    size: usize,
    align: usize,
    out_err: *mut i32,
) -> *mut u8 {
    let state = unsafe { &*ctx.cast::<Arc<SegmentTracker>>() };
    let prev = state.active_bytes.fetch_add(size, Ordering::SeqCst);
    if prev.saturating_add(size) > state.budget {
        state.active_bytes.fetch_sub(size, Ordering::SeqCst);
        if !out_err.is_null() {
            unsafe { *out_err = BridgeStatus::MemoryBudget.as_i32() };
        }
        return ptr::null_mut();
    }
    let Ok(layout) = Layout::from_size_align(size, align) else {
        state.active_bytes.fetch_sub(size, Ordering::SeqCst);
        return ptr::null_mut();
    };
    let raw = unsafe { alloc(layout) };
    if raw.is_null() {
        state.active_bytes.fetch_sub(size, Ordering::SeqCst);
        return ptr::null_mut();
    }
    state.active_slabs.fetch_add(1, Ordering::SeqCst);
    if !out_err.is_null() {
        unsafe { *out_err = 0 };
    }
    raw
}

unsafe extern "C" fn seg_dealloc(ctx: *mut c_void, raw: *mut u8, size: usize, align: usize) {
    let state = unsafe { &*ctx.cast::<Arc<SegmentTracker>>() };
    if let Ok(layout) = Layout::from_size_align(size, align) {
        unsafe { dealloc(raw, layout) };
    }
    state.active_bytes.fetch_sub(size, Ordering::SeqCst);
    state.active_slabs.fetch_sub(1, Ordering::SeqCst);
}

unsafe extern "C" fn seg_drop(ctx: *mut c_void) {
    if !ctx.is_null() {
        let boxed = unsafe { Box::from_raw(ctx.cast::<Arc<SegmentTracker>>()) };
        boxed.dropped.store(true, Ordering::SeqCst);
        drop(boxed);
    }
}

fn make_seg(budget: usize) -> (MojoAllocatorVTable, Arc<SegmentTracker>) {
    let state = Arc::new(SegmentTracker {
        budget,
        active_bytes: AtomicUsize::new(0),
        active_slabs: AtomicUsize::new(0),
        dropped: AtomicBool::new(false),
    });
    let ctx = Box::into_raw(Box::new(Arc::clone(&state))).cast::<c_void>();
    (
        MojoAllocatorVTable {
            ctx,
            allocate: seg_alloc,
            deallocate: seg_dealloc,
            drop_ctx: seg_drop,
        },
        state,
    )
}

#[derive(Default)]
struct WakeSignal {
    fired: Mutex<bool>,
    cv: Condvar,
}

impl WakeSignal {
    fn wake(&self) {
        let mut g = match self.fired.lock() {
            Ok(guard) => guard,
            Err(poison) => poison.into_inner(),
        };
        *g = true;
        drop(g);
        self.cv.notify_all();
    }

    #[allow(clippy::significant_drop_tightening)]
    fn wait(&self, timeout: Duration) -> bool {
        let guard = match self.fired.lock() {
            Ok(guard) => guard,
            Err(poison) => poison.into_inner(),
        };
        let (mut g, _) = match self.cv.wait_timeout_while(guard, timeout, |fired| !*fired) {
            Ok(res) => res,
            Err(poison) => poison.into_inner(),
        };
        let ok = *g;
        *g = false;
        drop(g);
        ok
    }
}

unsafe extern "C" fn wake_cb(ctx: *mut c_void) {
    if !ctx.is_null() {
        let sig = unsafe { &*ctx.cast::<WakeSignal>() };
        sig.wake();
    }
}

/// Shared assertions recorded inside the ASGI request handler (both Tier-1 `fast_sync` and Tier-2).
struct HandlerObservations {
    fast_sync_hits: AtomicUsize,
    async_hits: AtomicUsize,
    trace_id_matched: AtomicUsize,
    parent_span_matched: AtomicUsize,
    baggage_matched: AtomicUsize,
}

const EXPECTED_TRACE_ID: [u8; 16] = [
    0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99,
];
const EXPECTED_PARENT_SPAN_ID: [u8; 8] = [0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80];

fn inspect_projected_otel(obs: &HandlerObservations, invocation: *mut c_void) {
    let mut entry = AsgiExtensionEntry {
        extension_id: 0,
        data: AsgiSlice {
            data: ptr::null(),
            len: 0,
        },
        opaque_handle: ptr::null_mut(),
    };
    let status =
        unsafe { asgi_invocation_extension_find(invocation, EXT_OTEL_CONTEXT_ID, &raw mut entry) };
    if status != AsgiStatus::Ok.as_i32()
        || entry.data.len < PROJECTED_OTEL_HEADER_BYTES
        || entry.data.data.is_null()
    {
        return;
    }
    let header = unsafe { core::slice::from_raw_parts(entry.data.data, entry.data.len) };
    if header.first() == Some(&1)
        && header.get(1) == Some(&1)
        && header.get(8..24) == Some(EXPECTED_TRACE_ID.as_slice())
    {
        obs.trace_id_matched.fetch_add(1, Ordering::SeqCst);
    }
    if header.get(32) == Some(&1)
        && header.get(40..48) == Some(EXPECTED_PARENT_SPAN_ID.as_slice())
        && header.get(24..32) != Some(EXPECTED_PARENT_SPAN_ID.as_slice())
    {
        obs.parent_span_matched.fetch_add(1, Ordering::SeqCst);
    }
    if !entry.opaque_handle.is_null() {
        let key = MojoSlice::from_bytes(b"cafe");
        let mut buf = [0_u8; 32];
        let mut out_len = 0_usize;
        let mut ok = 0_u8;
        let rc = unsafe {
            effect_otel_context_baggage_get(
                entry.opaque_handle.cast(),
                &raw const key,
                buf.as_mut_ptr(),
                buf.len(),
                &raw mut out_len,
                &raw mut ok,
            )
        };
        if rc == 0 && ok == 1 && buf.get(..out_len) == Some(b"espresso".as_slice()) {
            obs.baggage_matched.fetch_add(1, Ordering::SeqCst);
        }
    }
}

unsafe extern "C" fn fast_sync_handler(
    app_ctx: *mut c_void,
    invocation: *mut c_void,
    scope_view: *const AsgiScopeHeaderView,
    out_reply: *mut AsgiQuickReply,
) -> i32 {
    let obs = unsafe { &*app_ctx.cast::<HandlerObservations>() };
    let view = unsafe { &*scope_view };
    let path = if view.path.len > 0 && !view.path.data.is_null() {
        unsafe { core::slice::from_raw_parts(view.path.data, view.path.len) }
    } else {
        b""
    };
    if path == b"/fast" {
        obs.fast_sync_hits.fetch_add(1, Ordering::SeqCst);
        inspect_projected_otel(obs, invocation);
        static BODY: &[u8] = b"fast-otel-ok";
        unsafe {
            (*out_reply).status = 200;
            (*out_reply).body_kind = ASGI_QUICK_BODY_STATIC;
            (*out_reply).static_body = AsgiSlice {
                data: BODY.as_ptr(),
                len: BODY.len(),
            };
        }
        return AsgiStatus::DoneQuickReply.as_i32();
    }
    AsgiStatus::Pending.as_i32()
}

struct AsyncDriver {
    obs: *const HandlerObservations,
    invocation: *mut c_void,
}

unsafe extern "C" fn driver_start(
    app_ctx: *mut c_void,
    invocation: *mut c_void,
    scope_kind: u8,
    _scope_view: *const AsgiScopeHeaderView,
    wake_ctx: *mut c_void,
    wake_fn: unsafe extern "C" fn(*mut c_void),
    _out_quick: *mut AsgiQuickReply,
    out_driver: *mut *mut c_void,
) -> i32 {
    if scope_kind != ASGI_SCOPE_HTTP {
        return AsgiStatus::Ok.as_i32();
    }
    let drv = Box::into_raw(Box::new(AsyncDriver {
        obs: app_ctx.cast(),
        invocation,
    }))
    .cast();
    unsafe {
        *out_driver = drv;
        wake_fn(wake_ctx);
    }
    AsgiStatus::Pending.as_i32()
}

unsafe extern "C" fn driver_poll(driver: *mut c_void) -> i32 {
    let d = unsafe { &*driver.cast::<AsyncDriver>() };
    let obs = unsafe { &*d.obs };
    obs.async_hits.fetch_add(1, Ordering::SeqCst);
    inspect_projected_otel(obs, d.invocation);
    static BODY: &[u8] = b"async-otel-ok";
    let body = AsgiSlice {
        data: BODY.as_ptr(),
        len: BODY.len(),
    };
    let _ = unsafe {
        asgi_bridge_send_http_complete_static(d.invocation, 200, ptr::null(), 0, &raw const body)
    };
    AsgiStatus::Ok.as_i32()
}

const unsafe extern "C" fn driver_cancel(_: *mut c_void) {}
unsafe extern "C" fn driver_destroy(driver: *mut c_void) {
    if !driver.is_null() {
        drop(unsafe { Box::from_raw(driver.cast::<AsyncDriver>()) });
    }
}

#[test]
fn asgi_request_hooks_propagate_w3c_and_drain_to_zero_bytes() -> Result<(), String> {
    // 1. Prepare OTel bridge inside dedicated Region[OtelSeg].
    let otel_cap = COtelCapacity {
        spans: 32,
        name_bytes: 128,
        annotations: 8,
        annotation_bytes: 512,
        signal_records: 16,
        signal_record_bytes: 2048,
        event_name_bytes: 128,
        signal_attributes: 16,
        signal_links: 4,
        metric_descriptors: 16,
        metric_series_per_descriptor: 8,
        metric_drafts: 4,
        metric_labels_per_series: 8,
        metric_label_bytes_per_series: 512,
        propagation_carriers: 8,
        propagation_fields: 16,
        propagation_values: 32,
        propagation_bytes: 2048,
        export_batches: 4,
        export_bytes_per_batch: 4096,
        controls_frames: 64,
        diagnostic_entries: 16,
        diagnostic_message_bytes: 256,
        diagnostic_snapshots: 2,
        lifecycle_additional_observers: 2,
        shutdown_workers: 1,
        shutdown_panic_bytes: 256,
        shutdown_worker_stack_bytes: 1024 * 1024,
        parker_slots: 8,
        run_frame_size: effect_otel_bridge::demand::min_run_frame_bytes(),
        blocking_queue_capacity: 4,
        blocking_workers: 1,
        context_slots: 16,
    };
    assert!(otel_cap.controls_frames >= MIN_ASGI_CONTROL_FRAMES);
    let mut otel_demand = COtelDemand::default();
    assert_eq!(
        unsafe { effect_otel_query_demand(&raw const otel_cap, &raw mut otel_demand) },
        0
    );
    let otel_budget = COtelSegmentBudget {
        total_segment_bytes: otel_demand.min_total_bytes + 512 * 1024,
        alignment: otel_demand.required_alignment,
        signals_bytes: otel_demand.min_signals_bytes + 64 * 1024,
        metrics_bytes: otel_demand.min_metrics_bytes + 64 * 1024,
        carriers_bytes: otel_demand.min_carriers_bytes + 32 * 1024,
        export_bytes: otel_demand.min_export_bytes + 32 * 1024,
        lifecycle_bytes: otel_demand.min_lifecycle_bytes + 128 * 1024,
        shutdown_bytes: otel_demand.min_shutdown_bytes + 64 * 1024,
    };
    let otel_limits = COtelExportLimits {
        trace_interval_ms: 100,
        log_interval_ms: 100,
        metric_interval_ms: 60_000,
        shutdown_budget_ms: 5_000,
        max_export_timeout_ms: 5_000,
        native_access: 32,
        trace_queue: 32,
        trace_batch: 8,
        trace_record_bytes: 512,
        log_queue: 32,
        log_batch: 8,
        log_record_bytes: 512,
        metric_series_limit: 64,
        metrics_per_export: 32,
        max_concurrent_exports: 1,
        max_events_per_span: 64,
        max_attributes_per_span: 64,
        max_links_per_span: 16,
        max_attributes_per_event: 32,
        max_attributes_per_link: 32,
        reserved_u32: 0,
        log_nesting: 4,
        temporality: 0,
        log_routing: 0,
        flush_before_shutdown: 1,
        provider_mode: OTEL_PROVIDER_IN_MEMORY,
        span_level: OTEL_SPAN_LEVEL_INFO,
        pad0: 0,
        pad1: 0,
    };

    let (otel_vt, otel_seg) = make_seg(otel_budget.total_segment_bytes + 64 * 1024);
    let scope_s = MojoSlice::from_bytes(b"asgi.otel.test");
    let svc_s = MojoSlice::from_bytes(b"asgi-cafe");
    let mut otel_status = 0;
    let otel_handle = unsafe {
        effect_otel_create(
            &raw const otel_vt,
            &raw const otel_budget,
            &raw const otel_cap,
            &raw const otel_limits,
            &raw const scope_s,
            &raw const svc_s,
            &raw mut otel_status,
        )
    };
    assert!(!otel_handle.is_null(), "otel_create failed: {otel_status}");

    // 2. Prepare ASGI Rust runtime inside separate dedicated Region[RustServerSeg].
    let tokio_cfg = AsgiTokioConfig {
        worker_threads: 2,
        max_blocking_threads: 2,
        task_admission_limit: 16,
        blocking_admission_limit: 4,
        prepared_timers: 16,
        install_os_signal_cancel: 0,
        pad: [0; 3],
        diag_entries: 16,
        diag_messages: 32,
        diag_bytes_per_message: 256,
        diag_snapshots: 1,
    };
    let host_cap = AsgiHostCapacities {
        max_connections: 16,
        max_concurrent_requests: 8,
        max_queued_requests: 4,
        queue_wait_ms: 1000,
        body_frames_per_request: 8,
        max_body_chunk_bytes: 16_384,
        native_byte_buffers: 16,
        native_bytes_per_buffer: 16_384,
        max_response_header_fields: 32,
        max_response_header_bytes: 4096,
        max_ws_connections: 4,
        ws_max_message_bytes: 65_536,
        ws_read_buffer_bytes: 16_384,
        ws_write_buffer_bytes: 16_384,
        ws_max_write_buffer_bytes: 65_536,
        ws_max_frame_bytes: 16_384,
        max_scope_extensions: 4,
        drain_timeout_ms: 2000,
        http1_header_timeout_ms: 5000,
        idle_timeout_ms: 10_000,
        protocols: 1,
        enable_websockets: 0,
        enable_lifespan: 0,
        pad: 0,
    };
    let floor = compute_rust_demand(&tokio_cfg, &host_cap).map_err(|e| format!("{e:?}"))?;
    let asgi_budget = AsgiRustSegmentBudget {
        total_segment_bytes: floor.min_total_bytes + 2 * 1024 * 1024,
        alignment: floor.required_alignment,
        host_meta_bytes: floor.min_host_meta_bytes + 512 * 1024,
        tokio_bytes: floor.min_tokio_bytes + 128 * 1024,
        requests_bytes: floor.min_requests_bytes + 256 * 1024,
        bodies_bytes: floor.min_bodies_bytes + 256 * 1024,
        websocket_bytes: floor.min_websocket_bytes + 64 * 1024,
        bridge_bytes: floor.min_bridge_bytes + 64 * 1024,
        optional_process_bytes: 0,
    };
    let (asgi_vt, asgi_seg) = make_seg(asgi_budget.total_segment_bytes + 64 * 1024);
    let mut rt_status = 0;
    let rt = unsafe {
        asgi_tokio_runtime_create(
            &raw const asgi_vt,
            &raw const asgi_budget,
            &raw const tokio_cfg,
            &raw mut rt_status,
        )
    };
    assert!(!rt.is_null(), "asgi runtime create failed: {rt_status}");

    // 3. Install OtelAsgiHook onto AsgiExtensions.
    let extensions = asgi_extensions_new();
    assert!(!extensions.is_null());
    let prefix = MojoSlice::from_bytes(b"asgi");
    let mut stats_handle: *mut OtelAsgiHookStatsHandle = ptr::null_mut();
    assert_eq!(
        unsafe {
            effect_otel_install_asgi_hook(
                extensions.cast(),
                otel_handle,
                &raw const prefix,
                1,
                &raw mut stats_handle,
            )
        },
        0
    );
    assert!(!stats_handle.is_null());

    // 4. Start live ASGI host on 127.0.0.1:0.
    let obs = Box::new(HandlerObservations {
        fast_sync_hits: AtomicUsize::new(0),
        async_hits: AtomicUsize::new(0),
        trace_id_matched: AtomicUsize::new(0),
        parent_span_matched: AtomicUsize::new(0),
        baggage_matched: AtomicUsize::new(0),
    });
    let app = AsgiAppVTable {
        app_ctx: (&raw const *obs).cast_mut().cast(),
        start: driver_start,
        poll: driver_poll,
        cancel: driver_cancel,
        destroy: driver_destroy,
        fast_sync: Some(fast_sync_handler),
    };
    let wake = Box::new(WakeSignal::default());
    let bind_slice = AsgiSlice {
        data: b"127.0.0.1:0".as_ptr(),
        len: 11,
    };
    let root_slice = AsgiSlice {
        data: ptr::null(),
        len: 0,
    };
    let mut host_status = 0;
    let host = unsafe {
        asgi_host_start(
            rt,
            &raw const host_cap,
            &raw const app,
            &raw const bind_slice,
            &raw const root_slice,
            extensions,
            (&raw const *wake).cast_mut().cast(),
            wake_cb,
            &raw mut host_status,
        )
    };
    assert!(!host.is_null(), "asgi_host_start failed: {host_status}");

    let mut bound = AsgiBoundAddr::default();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let rc = unsafe { asgi_host_poll_ready(host, &raw mut bound) };
        if rc == 0 {
            break;
        }
        assert!(
            rc == AsgiStatus::Pending.as_i32(),
            "host startup failed: {rc}"
        );
        assert!(Instant::now() < deadline, "host startup timed out");
        let _ = wake.wait(Duration::from_millis(50));
    }
    assert!(bound.port > 0);

    // 5. Send TWO live HTTP/1.1 requests with W3C traceparent + baggage:
    //    - GET /fast  (Tier-1 fast_sync)
    //    - GET /async (Tier-2 async Effect)
    let client_rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| e.to_string())?;
    let port = bound.port;
    client_rt.block_on(async move {
        for (path, expected_body) in [("/fast", "fast-otel-ok"), ("/async", "async-otel-ok")] {
            let mut stream = tokio::net::TcpStream::connect(("127.0.0.1", port))
                .await
                .map_err(|e| e.to_string())?;
            let req = format!(
                "GET {path} HTTP/1.1\r\n\
                 Host: localhost\r\n\
                 traceparent: 00-aabbccddeeff00112233445566778899-1020304050607080-01\r\n\
                 baggage: cafe=espresso\r\n\
                 Connection: close\r\n\r\n"
            );
            stream
                .write_all(req.as_bytes())
                .await
                .map_err(|e| e.to_string())?;
            let mut resp = Vec::new();
            stream
                .read_to_end(&mut resp)
                .await
                .map_err(|e| e.to_string())?;
            let text = String::from_utf8_lossy(&resp);
            assert!(text.contains("200 OK"), "unexpected response: {text}");
            assert!(
                text.contains(expected_body),
                "missing body '{expected_body}' in: {text}"
            );
        }
        Ok::<(), String>(())
    })?;

    // 6. Gracefully drain & destroy ASGI host BEFORE closing OTel providers!
    let shut_wake = Box::new(WakeSignal::default());
    unsafe { asgi_host_request_shutdown(host) };
    let shut_deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let rc = unsafe {
            asgi_host_poll_shutdown(host, (&raw const *shut_wake).cast_mut().cast(), wake_cb)
        };
        if rc == 0 {
            break;
        }
        assert!(
            rc == AsgiStatus::Pending.as_i32(),
            "host shutdown failed: {rc}"
        );
        assert!(Instant::now() < shut_deadline, "host shutdown timed out");
        let _ = shut_wake.wait(Duration::from_millis(50));
    }
    unsafe {
        asgi_host_destroy(host);
        asgi_extensions_destroy(extensions);
        asgi_tokio_runtime_destroy(rt);
    }

    // Verify handler saw EXT_OTEL_CONTEXT across BOTH Tier-1 fast_sync AND Tier-2 async!
    assert_eq!(obs.fast_sync_hits.load(Ordering::SeqCst), 1);
    assert_eq!(obs.async_hits.load(Ordering::SeqCst), 1);
    assert_eq!(obs.trace_id_matched.load(Ordering::SeqCst), 2);
    assert_eq!(obs.parent_span_matched.load(Ordering::SeqCst), 2);
    assert_eq!(obs.baggage_matched.load(Ordering::SeqCst), 2);

    // Verify `RequestHooks` `on_exit` / `observe_completion` observed both requests!
    let mut asgi_stats = COtelAsgiStats::default();
    assert_eq!(
        unsafe { effect_otel_asgi_stats(stats_handle, &raw mut asgi_stats) },
        0
    );
    assert_eq!(asgi_stats.requests_traced, 2);
    assert_eq!(asgi_stats.completions_observed, 2);
    assert_eq!(asgi_stats.committed_completions, 2);
    assert_eq!(asgi_stats.failed_completions, 0);
    assert_eq!(asgi_stats.cleanup_failed_completions, 0);
    assert_eq!(asgi_stats.elapsed_observed, 2);
    assert_eq!(asgi_stats.last_trace_id, EXPECTED_TRACE_ID);
    assert_ne!(asgi_stats.last_span_id, [0; 8]);

    // 7. Now close OTel providers -> ordered `Logs -> Traces -> Metrics` teardown!
    let mut lc_report = COtelLifecycleReport::default();
    assert_eq!(
        unsafe { effect_otel_providers_close(otel_handle, 1, &raw mut lc_report) },
        0
    );
    assert_eq!(lc_report.closed, 1);
    assert_eq!(lc_report.failure_count, 0);
    assert_eq!(
        lc_report.shutdown_order,
        [OTEL_SIGNAL_LOGS, OTEL_SIGNAL_TRACES, OTEL_SIGNAL_METRICS, 0]
    );

    let mut im_stats = COtelInMemoryStats::default();
    assert_eq!(
        unsafe { effect_otel_in_memory_stats(otel_handle, &raw mut im_stats) },
        0
    );
    assert_eq!(im_stats.finished_spans, 2);
    assert_eq!(im_stats.exported_log_records, 2);
    assert_eq!(im_stats.logs_with_trace_id, 2);

    unsafe {
        effect_otel_asgi_stats_destroy(otel_handle, stats_handle);
        effect_otel_destroy(otel_handle);
    }

    // 8. Assert ZERO leaked slabs/bytes in BOTH consumer segments!
    assert!(asgi_seg.dropped.load(Ordering::SeqCst));
    assert_eq!(asgi_seg.active_slabs.load(Ordering::SeqCst), 0);
    assert_eq!(asgi_seg.active_bytes.load(Ordering::SeqCst), 0);
    assert!(otel_seg.dropped.load(Ordering::SeqCst));
    assert_eq!(otel_seg.active_slabs.load(Ordering::SeqCst), 0);
    assert_eq!(otel_seg.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}
