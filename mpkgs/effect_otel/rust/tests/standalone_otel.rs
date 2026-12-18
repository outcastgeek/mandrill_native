#![allow(clippy::too_many_lines, clippy::similar_names)]

//! Standalone Rust integration tests for `effect_otel_bridge` (ZERO HTTP/ASGI deps).
//!
//! Covers:
//! 1. Exact `effect_otel_query_demand` and undersized segment clean refusal (0 leaked slabs).
//! 2. In-memory exporters: spans, child propagation, typed attributes, events, links, status,
//!    correlated logs (live span & detached envelope), all 9 `NativeInstrumentKind` metrics +
//!    exact `LatencyUnit` precision checks, W3C `traceparent`/`baggage` extract & inject.
//! 3. `PreparedShutdownWorkers` concurrent live-span drain + exact `Logs -> Traces -> Metrics`
//!    flush & shutdown order + `0` leaked slabs on teardown.
//! 4. `PreparedExport` + `CheckedProcessor` bounded queue/record discard & delivery + 0 leaks.
//! 5. Noop provider & invalid `COtelExportLimits` rejection.

use core::ffi::c_void;
use core::mem::size_of;
use core::ptr;
use effect_otel_bridge::abi::{
    COtelCapacity, COtelDemand, COtelExportLimits, COtelExportStats, COtelInMemoryStats,
    COtelLifecycleReport, COtelMemoryReport, COtelSegmentBudget, COtelSpanContext,
    OTEL_ERR_CONFLICTING_METRIC_DEF, OTEL_ERR_EXPORT_CONFIG_BATCH, OTEL_ERR_INVALID_METRIC_DEF,
    OTEL_ERR_METRIC_PRECISION_LOSS, OTEL_ERR_METRIC_WRONG_KIND, OTEL_ERR_NO_ACTIVE_SPAN,
    OTEL_ERR_PROVIDER_CLOSED, OTEL_PROVIDER_IN_MEMORY, OTEL_PROVIDER_NOOP,
    OTEL_PROVIDER_PREPARED_EXPORT, OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE, OTEL_SIGNAL_LOGS,
    OTEL_SIGNAL_METRICS, OTEL_SIGNAL_TRACES, OTEL_SPAN_LEVEL_DEBUG, OTEL_SPAN_LEVEL_ERROR,
    OTEL_SPAN_LEVEL_INFO, OTEL_SPAN_LEVEL_TRACE, OTEL_SPAN_LEVEL_WARN,
};
use effect_otel_bridge::demand::{
    ACTIVE_STANDALONE_CONTROL_FRAMES, MIN_CONTROL_FRAMES, min_run_frame_bytes,
};
use effect_otel_bridge::{
    effect_otel_active_spans, effect_otel_context_baggage_get, effect_otel_context_clone,
    effect_otel_context_destroy, effect_otel_context_empty, effect_otel_context_inspect,
    effect_otel_context_with_baggage, effect_otel_create, effect_otel_destroy,
    effect_otel_export_stats, effect_otel_in_memory_has_metric, effect_otel_in_memory_has_span,
    effect_otel_in_memory_stats, effect_otel_log_emit, effect_otel_memory_usage,
    effect_otel_metric_record_native, effect_otel_metric_record_portable,
    effect_otel_metric_register, effect_otel_propagation_extract, effect_otel_propagation_inject,
    effect_otel_providers_close, effect_otel_providers_ensure_open, effect_otel_providers_flush,
    effect_otel_query_demand, effect_otel_span_attribute, effect_otel_span_current_context,
    effect_otel_span_event, effect_otel_span_finish, effect_otel_span_link, effect_otel_span_start,
    effect_otel_span_status,
};
use mojo_effect_bridge::abi::{BridgeStatus, MojoAllocatorVTable, MojoSlice};
use std::alloc::{Layout, alloc, dealloc};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

struct TestRegionState {
    limit_bytes: usize,
    active_bytes: AtomicUsize,
    active_slabs: AtomicUsize,
    dropped: AtomicBool,
}

unsafe extern "C" fn test_alloc(
    ctx: *mut c_void,
    size: usize,
    align: usize,
    out_err: *mut i32,
) -> *mut u8 {
    let state = unsafe { &*ctx.cast::<Arc<TestRegionState>>() };
    let prev = state.active_bytes.fetch_add(size, Ordering::SeqCst);
    if prev.saturating_add(size) > state.limit_bytes {
        state.active_bytes.fetch_sub(size, Ordering::SeqCst);
        if !out_err.is_null() {
            unsafe { *out_err = BridgeStatus::MemoryBudget.as_i32() };
        }
        return ptr::null_mut();
    }
    let Ok(layout) = Layout::from_size_align(size, align) else {
        state.active_bytes.fetch_sub(size, Ordering::SeqCst);
        if !out_err.is_null() {
            unsafe { *out_err = BridgeStatus::Invalid.as_i32() };
        }
        return ptr::null_mut();
    };
    let raw = unsafe { alloc(layout) };
    if raw.is_null() {
        state.active_bytes.fetch_sub(size, Ordering::SeqCst);
        if !out_err.is_null() {
            unsafe { *out_err = BridgeStatus::MemoryBudget.as_i32() };
        }
        return ptr::null_mut();
    }
    state.active_slabs.fetch_add(1, Ordering::SeqCst);
    if !out_err.is_null() {
        unsafe { *out_err = BridgeStatus::Ok.as_i32() };
    }
    raw
}

unsafe extern "C" fn test_dealloc(ctx: *mut c_void, ptr_raw: *mut u8, size: usize, align: usize) {
    let state = unsafe { &*ctx.cast::<Arc<TestRegionState>>() };
    if let Ok(layout) = Layout::from_size_align(size, align) {
        unsafe { dealloc(ptr_raw, layout) };
    }
    state.active_bytes.fetch_sub(size, Ordering::SeqCst);
    state.active_slabs.fetch_sub(1, Ordering::SeqCst);
}

unsafe extern "C" fn test_drop_ctx(ctx: *mut c_void) {
    if !ctx.is_null() {
        let boxed = unsafe { Box::from_raw(ctx.cast::<Arc<TestRegionState>>()) };
        boxed.dropped.store(true, Ordering::SeqCst);
        drop(boxed);
    }
}

fn make_vtable(limit_bytes: usize) -> (MojoAllocatorVTable, Arc<TestRegionState>) {
    let state = Arc::new(TestRegionState {
        limit_bytes,
        active_bytes: AtomicUsize::new(0),
        active_slabs: AtomicUsize::new(0),
        dropped: AtomicBool::new(false),
    });
    let ctx = Box::into_raw(Box::new(Arc::clone(&state))).cast::<c_void>();
    (
        MojoAllocatorVTable {
            ctx,
            allocate: test_alloc,
            deallocate: test_dealloc,
            drop_ctx: test_drop_ctx,
        },
        state,
    )
}

fn test_capacity() -> COtelCapacity {
    COtelCapacity {
        spans: 16,
        name_bytes: 128,
        annotations: 8,
        annotation_bytes: 512,
        signal_records: 8,
        signal_record_bytes: 2048,
        event_name_bytes: 128,
        signal_attributes: 16,
        signal_links: 4,
        metric_descriptors: 16,
        metric_series_per_descriptor: 8,
        metric_drafts: 4,
        metric_labels_per_series: 8,
        metric_label_bytes_per_series: 512,
        propagation_carriers: 4,
        propagation_fields: 16,
        propagation_values: 32,
        propagation_bytes: 2048,
        export_batches: 4,
        export_bytes_per_batch: 4096,
        controls_frames: 32,
        diagnostic_entries: 16,
        diagnostic_message_bytes: 256,
        diagnostic_snapshots: 2,
        lifecycle_additional_observers: 2,
        shutdown_workers: 1,
        shutdown_panic_bytes: 256,
        shutdown_worker_stack_bytes: 1024 * 1024,
        parker_slots: 8,
        run_frame_size: min_run_frame_bytes(),
        blocking_queue_capacity: 4,
        blocking_workers: 1,
        context_slots: 8,
    }
}

const fn test_limits(provider_mode: u8) -> COtelExportLimits {
    COtelExportLimits {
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
        provider_mode,
        span_level: OTEL_SPAN_LEVEL_INFO,
        pad0: 0,
        pad1: 0,
    }
}

const fn exact_budget_from_demand(d: COtelDemand) -> COtelSegmentBudget {
    COtelSegmentBudget {
        total_segment_bytes: d.min_total_bytes,
        alignment: d.required_alignment,
        signals_bytes: d.min_signals_bytes,
        metrics_bytes: d.min_metrics_bytes,
        carriers_bytes: d.min_carriers_bytes,
        export_bytes: d.min_export_bytes,
        lifecycle_bytes: d.min_lifecycle_bytes,
        shutdown_bytes: d.min_shutdown_bytes,
    }
}

const fn budget_from_demand(d: COtelDemand) -> COtelSegmentBudget {
    let signals = d.min_signals_bytes + 64 * 1024;
    let metrics = d.min_metrics_bytes + 64 * 1024;
    let carriers = d.min_carriers_bytes + 32 * 1024;
    let export = d.min_export_bytes + 32 * 1024;
    let lifecycle = d.min_lifecycle_bytes + 128 * 1024;
    let shutdown = d.min_shutdown_bytes + 64 * 1024;
    let total = signals + metrics + carriers + export + lifecycle + shutdown + 128 * 1024;
    COtelSegmentBudget {
        total_segment_bytes: total,
        alignment: d.required_alignment,
        signals_bytes: signals,
        metrics_bytes: metrics,
        carriers_bytes: carriers,
        export_bytes: export,
        lifecycle_bytes: lifecycle,
        shutdown_bytes: shutdown,
    }
}

fn pack_kv(pairs: &[(&str, &str)]) -> Vec<u8> {
    let mut out = Vec::new();
    for &(k, v) in pairs {
        out.extend_from_slice(&k.len().to_ne_bytes());
        out.extend_from_slice(k.as_bytes());
        out.extend_from_slice(&v.len().to_ne_bytes());
        out.extend_from_slice(v.as_bytes());
    }
    out
}

fn pack_baggage(entries: &[(&str, &str, &str)]) -> Vec<u8> {
    let mut out = Vec::new();
    for &(k, v, m) in entries {
        out.extend_from_slice(&k.len().to_ne_bytes());
        out.extend_from_slice(k.as_bytes());
        out.extend_from_slice(&v.len().to_ne_bytes());
        out.extend_from_slice(v.as_bytes());
        out.extend_from_slice(&m.len().to_ne_bytes());
        out.extend_from_slice(m.as_bytes());
    }
    out
}

fn pack_typed_attr_i64(key: &str, val: i64) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&key.len().to_ne_bytes());
    out.extend_from_slice(key.as_bytes());
    out.push(1);
    out.extend_from_slice(&val.to_ne_bytes());
    out
}

fn unpack_kv(bytes: &[u8]) -> Vec<(String, String)> {
    const WORD: usize = size_of::<usize>();
    let mut cursor = bytes;
    let mut out = Vec::new();
    while !cursor.is_empty() {
        let Some((kl, rest)) = cursor.split_first_chunk::<WORD>() else {
            break;
        };
        let klen = usize::from_ne_bytes(*kl);
        let Some((kb, rest)) = rest.split_at_checked(klen) else {
            break;
        };
        let Some((vl, rest)) = rest.split_first_chunk::<WORD>() else {
            break;
        };
        let vlen = usize::from_ne_bytes(*vl);
        let Some((vb, rest)) = rest.split_at_checked(vlen) else {
            break;
        };
        cursor = rest;
        if let (Ok(k), Ok(v)) = (core::str::from_utf8(kb), core::str::from_utf8(vb)) {
            out.push((k.to_owned(), v.to_owned()));
        }
    }
    out
}

#[test]
fn undersized_segment_refuses_cleanly_without_leaking() {
    let mut cap = test_capacity();
    cap.signal_record_bytes = 8192;
    let mut demand = COtelDemand::default();
    assert_eq!(
        unsafe { effect_otel_query_demand(&raw const cap, &raw mut demand) },
        BridgeStatus::Ok.as_i32()
    );
    assert!(demand.min_total_bytes > 0);
    assert!(demand.min_signals_bytes > 0);
    assert!(demand.min_metrics_bytes > 0);
    assert!(demand.min_carriers_bytes > 0);
    assert!(demand.min_export_bytes > 0);
    assert!(demand.min_lifecycle_bytes > 0);
    assert!(demand.min_shutdown_bytes > 0);

    // 1. Undersized logical budget rejected before allocation; vtable dropped cleanly.
    let mut too_small = budget_from_demand(demand);
    too_small.signals_bytes = demand.min_signals_bytes.saturating_sub(4096);
    let (vt, state) = make_vtable(too_small.total_segment_bytes);
    let limits = test_limits(OTEL_PROVIDER_NOOP);
    let scope = MojoSlice::from_bytes(b"test.scope");
    let svc = MojoSlice::from_bytes(b"test.svc");
    let mut status = 0;
    let handle = unsafe {
        effect_otel_create(
            &raw const vt,
            &raw const too_small,
            &raw const cap,
            &raw const limits,
            &raw const scope,
            &raw const svc,
            &raw mut status,
        )
    };
    assert!(handle.is_null());
    assert_eq!(status, BridgeStatus::MemoryBudget.as_i32());
    assert!(state.dropped.load(Ordering::SeqCst));
    assert_eq!(state.active_slabs.load(Ordering::SeqCst), 0);
    assert_eq!(state.active_bytes.load(Ordering::SeqCst), 0);

    // 2. Allocator-level refusal (backing limit < total_segment_bytes) cleans up cleanly.
    let budget = budget_from_demand(demand);
    let (vt2, state2) = make_vtable(4096);
    let mut status2 = 0;
    let handle2 = unsafe {
        effect_otel_create(
            &raw const vt2,
            &raw const budget,
            &raw const cap,
            &raw const limits,
            &raw const scope,
            &raw const svc,
            &raw mut status2,
        )
    };
    assert!(handle2.is_null());
    assert_eq!(status2, BridgeStatus::MemoryBudget.as_i32());
    assert!(state2.dropped.load(Ordering::SeqCst));
    assert_eq!(state2.active_slabs.load(Ordering::SeqCst), 0);
    assert_eq!(state2.active_bytes.load(Ordering::SeqCst), 0);
}

#[test]
fn in_memory_signals_metrics_propagation_and_ordered_shutdown() {
    let mut cap = test_capacity();
    cap.signal_record_bytes = 8192;
    let mut demand = COtelDemand::default();
    assert_eq!(
        unsafe { effect_otel_query_demand(&raw const cap, &raw mut demand) },
        BridgeStatus::Ok.as_i32()
    );
    let budget = budget_from_demand(demand);
    let (vt, region_state) = make_vtable(budget.total_segment_bytes + 64 * 1024);
    let limits = test_limits(OTEL_PROVIDER_IN_MEMORY);
    let scope = MojoSlice::from_bytes(b"cafe.otel");
    let svc = MojoSlice::from_bytes(b"cafe-api");
    let mut status = 0;

    let handle = unsafe {
        effect_otel_create(
            &raw const vt,
            &raw const budget,
            &raw const cap,
            &raw const limits,
            &raw const scope,
            &raw const svc,
            &raw mut status,
        )
    };
    assert!(!handle.is_null(), "create failed with status {status}");
    assert_eq!(status, BridgeStatus::Ok.as_i32());
    assert_eq!(
        unsafe { effect_otel_providers_ensure_open(handle) },
        BridgeStatus::Ok.as_i32()
    );

    // 1. W3C traceparent + baggage extraction -> baggage update -> injection via PreparedPropagationCarriers.
    let incoming_headers = pack_kv(&[
        (
            "traceparent",
            "00-0123456789abcdef0123456789abcdef-1111222233334444-01",
        ),
        ("baggage", "tenant=roastery"),
    ]);
    let headers_slice = MojoSlice::from_bytes(&incoming_headers);
    let mut ext_status = 0;
    let extracted_ctx = unsafe {
        effect_otel_propagation_extract(
            handle,
            ptr::null(),
            &raw const headers_slice,
            &raw mut ext_status,
        )
    };
    assert!(!extracted_ctx.is_null());
    assert_eq!(ext_status, BridgeStatus::Ok.as_i32());

    let mut sc_info = COtelSpanContext::default();
    assert_eq!(
        unsafe { effect_otel_context_inspect(extracted_ctx, &raw mut sc_info) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(sc_info.is_valid, 1);
    assert_eq!(
        sc_info.trace_id,
        [
            0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab,
            0xcd, 0xef
        ]
    );
    assert_eq!(
        sc_info.span_id,
        [0x11, 0x11, 0x22, 0x22, 0x33, 0x33, 0x44, 0x44]
    );
    assert_eq!(sc_info.baggage_count, 1);

    // Add second baggage entry and inspect.
    let extra_bag = pack_baggage(&[("tier", "gold", "")]);
    let extra_bag_slice = MojoSlice::from_bytes(&extra_bag);
    let mut bag_status = 0;
    let enriched_ctx = unsafe {
        effect_otel_context_with_baggage(
            handle,
            extracted_ctx,
            &raw const extra_bag_slice,
            &raw mut bag_status,
        )
    };
    assert!(!enriched_ctx.is_null());
    assert_eq!(bag_status, BridgeStatus::Ok.as_i32());

    let key_slice = MojoSlice::from_bytes(b"tenant");
    let mut val_buf = [0_u8; 64];
    let mut val_len = 0_usize;
    let mut found = 0_u8;
    assert_eq!(
        unsafe {
            effect_otel_context_baggage_get(
                enriched_ctx,
                &raw const key_slice,
                val_buf.as_mut_ptr(),
                val_buf.len(),
                &raw mut val_len,
                &raw mut found,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(found, 1);
    assert_eq!(val_buf.get(..val_len), Some(b"roastery".as_slice()));

    // Inject enriched context into packed W3C headers (exercises CarrierLease::clear_zeroed()).
    let mut inject_buf = [0_u8; 512];
    let mut inject_len = 0_usize;
    assert_eq!(
        unsafe {
            effect_otel_propagation_inject(
                handle,
                enriched_ctx,
                inject_buf.as_mut_ptr(),
                inject_buf.len(),
                &raw mut inject_len,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    let injected = inject_buf
        .get(..inject_len)
        .map_or_else(Vec::new, unpack_kv);
    assert!(injected.iter().any(|(k, v)| {
        k.eq_ignore_ascii_case("traceparent")
            && v == "00-0123456789abcdef0123456789abcdef-1111222233334444-01"
    }));
    assert!(
        injected
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("baggage")
                && v.contains("tenant=roastery")
                && v.contains("tier=gold"))
    );

    // 2. Start root span under extracted W3C context, add attributes/events/link/status, child span, logs.
    let root_name = MojoSlice::from_bytes(b"order.checkout");
    let root_ann = pack_kv(&[("service", "orders")]);
    let root_ann_slice = MojoSlice::from_bytes(&root_ann);
    let mut root_span_handle = 0_u64;
    let mut root_ctx_info = COtelSpanContext::default();
    let start_rc = unsafe {
        effect_otel_span_start(
            handle,
            &raw const root_name,
            1, // SpanKind::Server
            0,
            enriched_ctx,
            &raw const root_ann_slice,
            ptr::null(),
            ptr::null(),
            &raw mut root_span_handle,
            &raw mut root_ctx_info,
        )
    };
    let diags = unsafe { (&*handle).drain_diagnostics() };
    assert_eq!(
        start_rc,
        BridgeStatus::Ok.as_i32(),
        "span_start failed with {start_rc}, diagnostics={diags:?}"
    );
    assert_ne!(root_span_handle, 0);
    assert_eq!(root_ctx_info.trace_id, sc_info.trace_id);
    assert_ne!(root_ctx_info.span_id, sc_info.span_id);
    assert_eq!(unsafe { effect_otel_active_spans(handle) }, 1);

    // Typed attributes (string, bool, i64, f64).
    let k_str = MojoSlice::from_bytes(b"order.id");
    let v_str = MojoSlice::from_bytes(b"ord-104");
    assert_eq!(
        unsafe {
            effect_otel_span_attribute(
                handle,
                root_span_handle,
                &raw const k_str,
                3,
                0,
                0,
                0.0,
                &raw const v_str,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    let k_bool = MojoSlice::from_bytes(b"order.paid");
    assert_eq!(
        unsafe {
            effect_otel_span_attribute(
                handle,
                root_span_handle,
                &raw const k_bool,
                0,
                1,
                0,
                0.0,
                ptr::null(),
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    let k_i64 = MojoSlice::from_bytes(b"order.cups");
    assert_eq!(
        unsafe {
            effect_otel_span_attribute(
                handle,
                root_span_handle,
                &raw const k_i64,
                1,
                0,
                3,
                0.0,
                ptr::null(),
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    let k_f64 = MojoSlice::from_bytes(b"order.total");
    assert_eq!(
        unsafe {
            effect_otel_span_attribute(
                handle,
                root_span_handle,
                &raw const k_f64,
                2,
                0,
                0,
                14.5,
                ptr::null(),
            )
        },
        BridgeStatus::Ok.as_i32()
    );

    // Event with attributes + Link + Status::Ok.
    let ev_name = MojoSlice::from_bytes(b"order.accepted");
    let ev_attrs = pack_typed_attr_i64("queue.pos", 2);
    let ev_attrs_slice = MojoSlice::from_bytes(&ev_attrs);
    assert_eq!(
        unsafe {
            effect_otel_span_event(
                handle,
                root_span_handle,
                &raw const ev_name,
                &raw const ev_attrs_slice,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe {
            effect_otel_span_link(
                handle,
                root_span_handle,
                sc_info.trace_id.as_ptr(),
                sc_info.span_id.as_ptr(),
                1,
                1,
                ptr::null(),
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe { effect_otel_span_status(handle, root_span_handle, 1, ptr::null()) },
        BridgeStatus::Ok.as_i32()
    );

    // Child span inherits same trace_id from live root_span_handle.
    let child_name = MojoSlice::from_bytes(b"db.insert_order");
    let mut child_handle = 0_u64;
    let mut child_ctx_info = COtelSpanContext::default();
    assert_eq!(
        unsafe {
            effect_otel_span_start(
                handle,
                &raw const child_name,
                2, // SpanKind::Client
                root_span_handle,
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                &raw mut child_handle,
                &raw mut child_ctx_info,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(child_ctx_info.trace_id, root_ctx_info.trace_id);
    assert_ne!(child_ctx_info.span_id, root_ctx_info.span_id);
    assert_eq!(unsafe { effect_otel_active_spans(handle) }, 2);

    // Correlated log inside child span + detached log inside envelope.
    let log_msg = MojoSlice::from_bytes(b"inserted row");
    assert_eq!(
        unsafe {
            effect_otel_log_emit(
                handle,
                1, // Info
                &raw const log_msg,
                child_handle,
                ptr::null(),
                ptr::null(),
            )
        },
        BridgeStatus::Ok.as_i32()
    );

    let mut cur_status = 0;
    let captured_ctx =
        unsafe { effect_otel_span_current_context(handle, root_span_handle, &raw mut cur_status) };
    assert!(!captured_ctx.is_null());
    assert_eq!(cur_status, BridgeStatus::Ok.as_i32());

    // Finish child span (Failed -> Error status), then root span (Succeeded).
    assert_eq!(
        unsafe { effect_otel_span_finish(handle, child_handle, 1, 0) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe { effect_otel_span_finish(handle, root_span_handle, 0, 0) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(unsafe { effect_otel_active_spans(handle) }, 0);

    // Detached log correlated with captured_ctx after span ended!
    let det_msg = MojoSlice::from_bytes(b"post-span audit");
    assert_eq!(
        unsafe {
            effect_otel_log_emit(
                handle,
                2, // Warn
                &raw const det_msg,
                0,
                captured_ctx,
                ptr::null(),
            )
        },
        BridgeStatus::Ok.as_i32()
    );

    // 3. Metrics: register exact ms latency histogram, verify precision check, conflict check,
    //    portable Counter/Gauge/Latency, AND all 9 NativeInstrumentKind variants!
    let wait_name = MojoSlice::from_bytes(b"cafe.wait_time");
    let ms_unit = MojoSlice::from_bytes(b"ms");
    assert_eq!(
        unsafe {
            effect_otel_metric_register(handle, &raw const wait_name, 7, &raw const ms_unit, 3)
        },
        BridgeStatus::Ok.as_i32()
    );
    // Conflicting re-registration rejected!
    let s_unit = MojoSlice::from_bytes(b"s");
    assert_eq!(
        unsafe {
            effect_otel_metric_register(handle, &raw const wait_name, 7, &raw const s_unit, 4)
        },
        OTEL_ERR_CONFLICTING_METRIC_DEF
    );
    // Exact 25ms succeeds; sub-ms (25ms + 500ns) returns PrecisionLoss!
    let lbls = pack_kv(&[("route", "checkout")]);
    let lbls_slice = MojoSlice::from_bytes(&lbls);
    assert_eq!(
        unsafe {
            effect_otel_metric_record_portable(
                handle,
                &raw const wait_name,
                2, // Latency
                3, // Commit
                &raw const lbls_slice,
                0,
                0,
                0,
                0.0,
                0,
                25_000_000,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe {
            effect_otel_metric_record_portable(
                handle,
                &raw const wait_name,
                2,
                3,
                &raw const lbls_slice,
                0,
                0,
                0,
                0.0,
                0,
                25_000_500,
            )
        },
        OTEL_ERR_METRIC_PRECISION_LOSS
    );

    // Record all 9 NativeInstrumentKind variants!
    let empty_unit = MojoSlice::empty();
    let native_names = [
        "native.counter_u64",
        "native.counter_f64",
        "native.updown_i64",
        "native.updown_f64",
        "native.gauge_i64",
        "native.gauge_u64",
        "native.gauge_f64",
        "native.hist_u64",
        "native.hist_f64",
    ];
    for (kind_code, name) in (0_u8..).zip(native_names) {
        let ns = MojoSlice::from_bytes(name.as_bytes());
        assert_eq!(
            unsafe {
                effect_otel_metric_record_native(
                    handle,
                    &raw const ns,
                    kind_code,
                    &raw const empty_unit,
                    0,
                    &raw const lbls_slice,
                    7,
                    -3,
                    2.5,
                )
            },
            BridgeStatus::Ok.as_i32(),
            "native kind {kind_code} ({name}) failed"
        );
    }

    // Flush while open & verify memory report across all 6 partitions.
    assert_eq!(
        unsafe { effect_otel_providers_flush(handle) },
        BridgeStatus::Ok.as_i32()
    );
    let mut mem_report = COtelMemoryReport::default();
    assert_eq!(
        unsafe { effect_otel_memory_usage(handle, &raw mut mem_report) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(mem_report.committed_bytes, budget.total_segment_bytes);
    assert!(mem_report.signals.active_bytes > 0);
    assert!(mem_report.metrics.active_bytes > 0);
    assert!(mem_report.carriers.active_bytes > 0);
    assert!(mem_report.lifecycle.active_bytes > 0);
    assert!(mem_report.shutdown.active_bytes > 0);

    // 4. Test concurrent live-span drain during PreparedShutdownWorkers close!
    let drain_name = MojoSlice::from_bytes(b"drain.held_span");
    let mut held_span = 0_u64;
    assert_eq!(
        unsafe {
            effect_otel_span_start(
                handle,
                &raw const drain_name,
                0,
                0,
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                &raw mut held_span,
                ptr::null_mut(),
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    // Single-thread safety guard refuses when fail_if_active_spans == 1!
    let mut busy_report = COtelLifecycleReport::default();
    assert_eq!(
        unsafe { effect_otel_providers_close(handle, 1, &raw mut busy_report) },
        BridgeStatus::MemoryBusy.as_i32()
    );

    // Spawn a thread to finish the held span after 30ms while main thread blocks on real drain!
    let handle_addr = handle as usize;
    let releaser = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(30));
        let ptr = handle_addr as *const effect_otel_bridge::OtelBridgeHandle;
        assert_eq!(
            unsafe { effect_otel_providers_ensure_open(ptr) },
            OTEL_ERR_PROVIDER_CLOSED
        );
        assert_eq!(
            unsafe { effect_otel_span_finish(ptr, held_span, 0, 0) },
            BridgeStatus::Ok.as_i32()
        );
    });

    let mut close_report = COtelLifecycleReport::default();
    assert_eq!(
        unsafe { effect_otel_providers_close(handle, 0, &raw mut close_report) },
        BridgeStatus::Ok.as_i32()
    );
    assert!(releaser.join().is_ok());

    assert_eq!(close_report.closed, 1);
    assert_eq!(close_report.failure_count, 0);
    assert_eq!(close_report.worker_panics, 0);
    assert_eq!(close_report.diagnostic_deliveries, 0);
    // Verify exact `Logs -> Traces -> Metrics` flush and shutdown order!
    assert_eq!(
        close_report.flush_order,
        [OTEL_SIGNAL_LOGS, OTEL_SIGNAL_TRACES, OTEL_SIGNAL_METRICS, 0]
    );
    assert_eq!(
        close_report.shutdown_order,
        [OTEL_SIGNAL_LOGS, OTEL_SIGNAL_TRACES, OTEL_SIGNAL_METRICS, 0]
    );

    // Inspect captured in-memory telemetry.
    let mut stats = COtelInMemoryStats::default();
    assert_eq!(
        unsafe { effect_otel_in_memory_stats(handle, &raw mut stats) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(stats.finished_spans, 3);
    assert!(stats.span_events_total >= 1);
    assert!(stats.span_links_total >= 1);
    assert!(stats.span_attributes_total >= 4);
    assert_eq!(stats.error_spans_total, 1);
    assert_eq!(stats.ok_spans_total, 1);
    assert_eq!(stats.exported_log_records, 2);
    assert_eq!(stats.logs_with_trace_id, 2);
    assert!(stats.exported_metric_batches >= 1);
    assert!(stats.exported_metric_points >= 10);
    assert_eq!(stats.trace_shutdown_called, 1);
    assert_eq!(stats.metric_shutdown_called, 1);
    assert_eq!(stats.log_shutdown_called, 1);
    assert_eq!(
        unsafe { effect_otel_in_memory_has_span(handle, &raw const root_name) },
        1
    );
    assert_eq!(
        unsafe { effect_otel_in_memory_has_metric(handle, &raw const wait_name) },
        1
    );

    // Cleanup every owned handle & assert 0 active slabs/bytes in consumer region!
    unsafe {
        effect_otel_context_destroy(handle, captured_ctx);
        effect_otel_context_destroy(handle, enriched_ctx);
        effect_otel_context_destroy(handle, extracted_ctx);
        let mut empty_status = 0;
        let empty = effect_otel_context_empty(handle, &raw mut empty_status);
        assert!(!empty.is_null());
        assert_eq!(empty_status, BridgeStatus::Ok.as_i32());
        effect_otel_context_destroy(handle, empty);
        effect_otel_destroy(handle);
    }
    assert!(region_state.dropped.load(Ordering::SeqCst));
    assert_eq!(region_state.active_slabs.load(Ordering::SeqCst), 0);
    assert_eq!(region_state.active_bytes.load(Ordering::SeqCst), 0);
}

#[test]
fn prepared_export_enforces_checked_processor_and_drains_cleanly() {
    let mut cap = test_capacity();
    cap.signal_record_bytes = 8192;
    let mut demand = COtelDemand::default();
    assert_eq!(
        unsafe { effect_otel_query_demand(&raw const cap, &raw mut demand) },
        BridgeStatus::Ok.as_i32()
    );
    let budget = budget_from_demand(demand);

    // Invalid batch config (`batch > queue`) rejected eagerly.
    let mut bad_limits = test_limits(OTEL_PROVIDER_PREPARED_EXPORT);
    bad_limits.trace_batch = bad_limits.trace_queue + 1;
    let (vt_bad, state_bad) = make_vtable(budget.total_segment_bytes + 64 * 1024);
    let scope = MojoSlice::from_bytes(b"export.scope");
    let svc = MojoSlice::from_bytes(b"export.svc");
    let mut bad_status = 0;
    let bad_handle = unsafe {
        effect_otel_create(
            &raw const vt_bad,
            &raw const budget,
            &raw const cap,
            &raw const bad_limits,
            &raw const scope,
            &raw const svc,
            &raw mut bad_status,
        )
    };
    assert!(bad_handle.is_null());
    assert_eq!(bad_status, OTEL_ERR_EXPORT_CONFIG_BATCH);
    assert!(state_bad.dropped.load(Ordering::SeqCst));
    assert_eq!(state_bad.active_slabs.load(Ordering::SeqCst), 0);

    // Valid PreparedExport mode with tight trace_record_bytes = 4096.
    let mut limits = test_limits(OTEL_PROVIDER_PREPARED_EXPORT);
    limits.trace_record_bytes = 4096;
    let (vt, state) = make_vtable(budget.total_segment_bytes + 64 * 1024);
    let mut status = 0;
    let handle = unsafe {
        effect_otel_create(
            &raw const vt,
            &raw const budget,
            &raw const cap,
            &raw const limits,
            &raw const scope,
            &raw const svc,
            &raw mut status,
        )
    };
    assert!(!handle.is_null(), "prepared export create failed: {status}");

    // Emit one normal span + one oversized span (> 768 bytes -> discarded by CheckedProcessor!).
    let ok_name = MojoSlice::from_bytes(b"ok.span");
    let mut sp1 = 0_u64;
    assert_eq!(
        unsafe {
            effect_otel_span_start(
                handle,
                &raw const ok_name,
                0,
                0,
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                &raw mut sp1,
                ptr::null_mut(),
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe { effect_otel_span_finish(handle, sp1, 0, 0) },
        BridgeStatus::Ok.as_i32()
    );

    let big_name = MojoSlice::from_bytes(b"oversized.span");
    let mut sp2 = 0_u64;
    assert_eq!(
        unsafe {
            effect_otel_span_start(
                handle,
                &raw const big_name,
                0,
                0,
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                &raw mut sp2,
                ptr::null_mut(),
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    let big_k = MojoSlice::from_bytes(b"payload");
    let big_val_str = "x".repeat(4500);
    let big_v = MojoSlice::from_bytes(big_val_str.as_bytes());
    assert_eq!(
        unsafe {
            effect_otel_span_attribute(
                handle,
                sp2,
                &raw const big_k,
                3,
                0,
                0,
                0.0,
                &raw const big_v,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe { effect_otel_span_finish(handle, sp2, 0, 0) },
        BridgeStatus::Ok.as_i32()
    );

    // Record a metric + close via PreparedShutdownWorkers.
    let c_name = MojoSlice::from_bytes(b"export.requests");
    assert_eq!(
        unsafe {
            effect_otel_metric_record_portable(
                handle,
                &raw const c_name,
                0,
                0,
                ptr::null(),
                0,
                1,
                0,
                0.0,
                0,
                0,
            )
        },
        BridgeStatus::Ok.as_i32()
    );

    let mut report = COtelLifecycleReport::default();
    assert_eq!(
        unsafe { effect_otel_providers_close(handle, 1, &raw mut report) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(report.closed, 1);

    let mut exp_stats = COtelExportStats::default();
    assert_eq!(
        unsafe { effect_otel_export_stats(handle, &raw mut exp_stats) },
        BridgeStatus::Ok.as_i32()
    );
    assert!(exp_stats.trace_batches_sent >= 1);
    assert!(exp_stats.trace_bytes_sent > 0);
    assert!(exp_stats.discarded_trace_records >= 1);
    assert!(exp_stats.metric_batches_sent >= 1);

    unsafe { effect_otel_destroy(handle) };
    assert!(state.dropped.load(Ordering::SeqCst));
    assert_eq!(state.active_slabs.load(Ordering::SeqCst), 0);
    assert_eq!(state.active_bytes.load(Ordering::SeqCst), 0);
}

#[test]
fn prepared_export_console_exports_all_signals_with_exact_demand_and_ordered_flush() {
    let mut cap = test_capacity();
    cap.signal_record_bytes = 8192;
    let mut demand = COtelDemand::default();
    assert_eq!(
        unsafe { effect_otel_query_demand(&raw const cap, &raw mut demand) },
        BridgeStatus::Ok.as_i32()
    );
    // Use the EXACT computed demand floor with zero extra padding!
    let budget = exact_budget_from_demand(demand);
    let (vt, state) = make_vtable(budget.total_segment_bytes);

    // Long periodic intervals guarantee all 3 signals flush deterministically during close()
    // in exact `Logs -> Traces -> Metrics` order via `PreparedExport` + `effect::StandardConsole`.
    let mut limits = test_limits(OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE);
    limits.trace_interval_ms = 60_000;
    limits.log_interval_ms = 60_000;
    limits.metric_interval_ms = 60_000;
    limits.trace_record_bytes = 4096;
    limits.log_record_bytes = 4096;
    let scope = MojoSlice::from_bytes(b"console.scope");
    let svc = MojoSlice::from_bytes(b"console.svc");
    let mut status = 0;

    let handle = unsafe {
        effect_otel_create(
            &raw const vt,
            &raw const budget,
            &raw const cap,
            &raw const limits,
            &raw const scope,
            &raw const svc,
            &raw mut status,
        )
    };
    assert!(
        !handle.is_null(),
        "console prepared export create failed with exact demand: status={status}"
    );
    assert_eq!(status, BridgeStatus::Ok.as_i32());

    // Emit span with typed attributes + correlated log + portable & native metrics.
    let span_name = MojoSlice::from_bytes(b"console.checkout");
    let mut span_handle = 0_u64;
    let mut span_ctx = COtelSpanContext::default();
    assert_eq!(
        unsafe {
            effect_otel_span_start(
                handle,
                &raw const span_name,
                1,
                0,
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                &raw mut span_handle,
                &raw mut span_ctx,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    let attr_k = MojoSlice::from_bytes(b"http.route");
    let attr_v = MojoSlice::from_bytes(b"/v1/console");
    assert_eq!(
        unsafe {
            effect_otel_span_attribute(
                handle,
                span_handle,
                &raw const attr_k,
                3,
                0,
                0,
                0.0,
                &raw const attr_v,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    let log_msg = MojoSlice::from_bytes(b"console telemetry line");
    assert_eq!(
        unsafe {
            effect_otel_log_emit(
                handle,
                1,
                &raw const log_msg,
                span_handle,
                ptr::null(),
                ptr::null(),
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe { effect_otel_span_finish(handle, span_handle, 0, 0) },
        BridgeStatus::Ok.as_i32()
    );

    let counter_name = MojoSlice::from_bytes(b"console.requests");
    assert_eq!(
        unsafe {
            effect_otel_metric_record_portable(
                handle,
                &raw const counter_name,
                0,
                0,
                ptr::null(),
                0,
                1,
                0,
                0.0,
                0,
                0,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    let gauge_name = MojoSlice::from_bytes(b"console.temp_c");
    assert_eq!(
        unsafe {
            effect_otel_metric_record_portable(
                handle,
                &raw const gauge_name,
                1,
                0,
                ptr::null(),
                1, // gauge_is_float
                0,
                0,
                21.5,
                0,
                0,
            )
        },
        BridgeStatus::Ok.as_i32()
    );

    let mut report = COtelLifecycleReport::default();
    assert_eq!(
        unsafe { effect_otel_providers_close(handle, 1, &raw mut report) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(report.closed, 1);
    assert_eq!(report.failure_count, 0);
    assert_eq!(report.worker_panics, 0);
    assert_eq!(report.diagnostic_deliveries, 0);
    assert_eq!(
        report.flush_order,
        [OTEL_SIGNAL_LOGS, OTEL_SIGNAL_TRACES, OTEL_SIGNAL_METRICS, 0]
    );

    let mut exp_stats = COtelExportStats::default();
    assert_eq!(
        unsafe { effect_otel_export_stats(handle, &raw mut exp_stats) },
        BridgeStatus::Ok.as_i32()
    );
    assert!(exp_stats.trace_batches_sent >= 1);
    assert!(exp_stats.trace_bytes_sent > 0);
    assert!(exp_stats.log_batches_sent >= 1);
    assert!(exp_stats.log_bytes_sent > 0);
    assert!(exp_stats.metric_batches_sent >= 1);
    assert!(exp_stats.metric_bytes_sent > 0);
    assert_eq!(exp_stats.discarded_trace_batches, 0);
    assert_eq!(exp_stats.discarded_log_batches, 0);
    assert_eq!(exp_stats.discarded_metric_batches, 0);

    unsafe { effect_otel_destroy(handle) };
    assert!(state.dropped.load(Ordering::SeqCst));
    assert_eq!(state.active_slabs.load(Ordering::SeqCst), 0);
    assert_eq!(state.active_bytes.load(Ordering::SeqCst), 0);
}

#[test]
fn exact_demand_floor_funds_in_memory_metrics_validation_and_repeated_flushes() {
    let mut cap = test_capacity();
    cap.signal_record_bytes = 8192;
    let mut demand = COtelDemand::default();
    assert_eq!(
        unsafe { effect_otel_query_demand(&raw const cap, &raw mut demand) },
        BridgeStatus::Ok.as_i32()
    );
    // Zero extra slack over computed exact demand.
    let budget = exact_budget_from_demand(demand);
    let (vt, state) = make_vtable(budget.total_segment_bytes);
    let limits = test_limits(OTEL_PROVIDER_IN_MEMORY);
    let scope = MojoSlice::from_bytes(b"exact.scope");
    let svc = MojoSlice::from_bytes(b"exact.svc");
    let mut status = 0;

    let handle = unsafe {
        effect_otel_create(
            &raw const vt,
            &raw const budget,
            &raw const cap,
            &raw const limits,
            &raw const scope,
            &raw const svc,
            &raw mut status,
        )
    };
    assert!(
        !handle.is_null(),
        "in-memory create failed with exact demand: status={status}"
    );

    // 1. Metric validation delegated to untouched `OtelMetricRecorder::native`:
    let empty_name = MojoSlice::empty();
    let empty_unit = MojoSlice::empty();
    assert_eq!(
        unsafe {
            effect_otel_metric_register(handle, &raw const empty_name, 0, &raw const empty_unit, 0)
        },
        OTEL_ERR_INVALID_METRIC_DEF
    );
    let bad_start = MojoSlice::from_bytes(b"1bad.name");
    assert_eq!(
        unsafe {
            effect_otel_metric_register(handle, &raw const bad_start, 0, &raw const empty_unit, 0)
        },
        OTEL_ERR_INVALID_METRIC_DEF
    );
    let too_long_str = "a".repeat(256);
    let too_long = MojoSlice::from_bytes(too_long_str.as_bytes());
    assert_eq!(
        unsafe {
            effect_otel_metric_register(handle, &raw const too_long, 0, &raw const empty_unit, 0)
        },
        OTEL_ERR_INVALID_METRIC_DEF
    );
    let good_name = MojoSlice::from_bytes(b"exact.non_ascii_unit");
    let bad_unit = MojoSlice::from_bytes("µs".as_bytes());
    assert_eq!(
        unsafe {
            effect_otel_metric_register(handle, &raw const good_name, 0, &raw const bad_unit, 0)
        },
        OTEL_ERR_INVALID_METRIC_DEF
    );

    // 2. Unregistered portable float gauge succeeds and locks the descriptor to float gauge.
    let temp_name = MojoSlice::from_bytes(b"orders.temp_c");
    assert_eq!(
        unsafe {
            effect_otel_metric_record_portable(
                handle,
                &raw const temp_name,
                1, // Gauge
                0,
                ptr::null(),
                1, // gauge_is_float
                0,
                0,
                93.5,
                0,
                0,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    // Recording an integer gauge on the float-registered gauge returns WrongKind.
    assert_eq!(
        unsafe {
            effect_otel_metric_record_portable(
                handle,
                &raw const temp_name,
                1, // Gauge
                0,
                ptr::null(),
                0, // integer gauge
                0,
                93,
                0.0,
                0,
                0,
            )
        },
        OTEL_ERR_METRIC_WRONG_KIND
    );

    // 3. Repeated flushes reuse the fixed PreparedBlockingProvider worker cleanly.
    for _ in 0..5 {
        assert_eq!(
            unsafe { effect_otel_providers_flush(handle) },
            BridgeStatus::Ok.as_i32()
        );
    }

    let mut report = COtelLifecycleReport::default();
    assert_eq!(
        unsafe { effect_otel_providers_close(handle, 1, &raw mut report) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(report.closed, 1);
    assert_eq!(report.failure_count, 0);
    assert_eq!(report.worker_panics, 0);
    assert_eq!(
        report.flush_order,
        [OTEL_SIGNAL_LOGS, OTEL_SIGNAL_TRACES, OTEL_SIGNAL_METRICS, 0]
    );
    assert_eq!(
        report.shutdown_order,
        [OTEL_SIGNAL_LOGS, OTEL_SIGNAL_TRACES, OTEL_SIGNAL_METRICS, 0]
    );

    unsafe { effect_otel_destroy(handle) };
    assert!(state.dropped.load(Ordering::SeqCst));
    assert_eq!(state.active_slabs.load(Ordering::SeqCst), 0);
    assert_eq!(state.active_bytes.load(Ordering::SeqCst), 0);
}

#[test]
fn full_span_capacity_mutations_and_standalone_effect_helpers_preserve_exact_budget() {
    let cap = test_capacity();
    let mut demand = COtelDemand::default();
    assert_eq!(
        unsafe { effect_otel_query_demand(&raw const cap, &raw mut demand) },
        BridgeStatus::Ok.as_i32()
    );
    let budget = exact_budget_from_demand(demand);
    let (vt, state) = make_vtable(budget.total_segment_bytes);
    let limits = test_limits(OTEL_PROVIDER_IN_MEMORY);
    let scope = MojoSlice::from_bytes(b"sat.scope");
    let svc = MojoSlice::from_bytes(b"sat.svc");
    let mut status = 0;

    let handle = unsafe {
        effect_otel_create(
            &raw const vt,
            &raw const budget,
            &raw const cap,
            &raw const limits,
            &raw const scope,
            &raw const svc,
            &raw mut status,
        )
    };
    assert!(!handle.is_null(), "create failed: status={status}");

    // Fill 100% of `cap.spans` simultaneously under exact demand!
    let mut active_handles = Vec::with_capacity(cap.spans);
    let span_name = MojoSlice::from_bytes(b"sat.span");
    for idx in 0..cap.spans {
        let mut h = 0_u64;
        let rc = unsafe {
            effect_otel_span_start(
                handle,
                &raw const span_name,
                0,
                0,
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                &raw mut h,
                ptr::null_mut(),
            )
        };
        let diags = unsafe { (&*handle).drain_diagnostics() };
        assert_eq!(
            rc,
            BridgeStatus::Ok.as_i32(),
            "span {idx} failed with {rc}, diags={diags:?}"
        );
        active_handles.push(h);
    }
    assert_eq!(unsafe { effect_otel_active_spans(handle) }, cap.spans);

    // Mutate and log on the last active span while 100% of span slots are occupied!
    let last_h = match active_handles.last() {
        Some(&h) => h,
        None => 0,
    };
    assert_ne!(last_h, 0);
    let k = MojoSlice::from_bytes(b"sat.k");
    let v = MojoSlice::from_bytes(b"sat.v");
    assert_eq!(
        unsafe {
            effect_otel_span_attribute(handle, last_h, &raw const k, 3, 0, 0, 0.0, &raw const v)
        },
        BridgeStatus::Ok.as_i32()
    );
    let ev = MojoSlice::from_bytes(b"sat.ev");
    assert_eq!(
        unsafe { effect_otel_span_event(handle, last_h, &raw const ev, ptr::null()) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe { effect_otel_span_status(handle, last_h, 1, ptr::null()) },
        BridgeStatus::Ok.as_i32()
    );
    let msg = MojoSlice::from_bytes(b"sat.log");
    assert_eq!(
        unsafe {
            effect_otel_log_emit(handle, 1, &raw const msg, last_h, ptr::null(), ptr::null())
        },
        BridgeStatus::Ok.as_i32()
    );

    // Verify nonexistent span rejection and standalone log emission through the regional C-ABI!
    assert_eq!(
        unsafe {
            effect_otel_span_attribute(handle, u64::MAX, &raw const k, 3, 0, 0, 0.0, &raw const v)
        },
        OTEL_ERR_NO_ACTIVE_SPAN
    );
    let standalone_msg = MojoSlice::from_bytes(b"standalone.effect.log");
    assert_eq!(
        unsafe {
            effect_otel_log_emit(
                handle,
                1,
                &raw const standalone_msg,
                0,
                ptr::null(),
                ptr::null(),
            )
        },
        BridgeStatus::Ok.as_i32()
    );

    for h in active_handles {
        assert_eq!(
            unsafe { effect_otel_span_finish(handle, h, 0, 0) },
            BridgeStatus::Ok.as_i32()
        );
    }
    assert_eq!(unsafe { effect_otel_active_spans(handle) }, 0);

    let mut report = COtelLifecycleReport::default();
    assert_eq!(
        unsafe { effect_otel_providers_close(handle, 1, &raw mut report) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(report.closed, 1);
    assert_eq!(report.failure_count, 0);

    let mut stats = COtelInMemoryStats::default();
    assert_eq!(
        unsafe { effect_otel_in_memory_stats(handle, &raw mut stats) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(stats.finished_spans, cap.spans as u64);
    assert!(stats.span_attributes_total >= 1);
    assert!(stats.span_events_total >= 1);
    assert_eq!(stats.ok_spans_total, 1);
    assert_eq!(stats.exported_log_records, 2);

    unsafe { effect_otel_destroy(handle) };
    assert!(state.dropped.load(Ordering::SeqCst));
    assert_eq!(state.active_slabs.load(Ordering::SeqCst), 0);
    assert_eq!(state.active_bytes.load(Ordering::SeqCst), 0);
}

#[test]
fn minimal_exact_floors_and_explicit_span_limits_validation() {
    // 1. Reject `controls_frames < MIN_CONTROL_FRAMES`, `shutdown_panic_bytes == 0`,
    //    and `diagnostic_message_bytes == 0` without arbitrary 16 / 64 floors.
    let mut bad_controls = test_capacity();
    bad_controls.controls_frames = MIN_CONTROL_FRAMES - 1;
    let mut demand = COtelDemand::default();
    assert_eq!(
        unsafe { effect_otel_query_demand(&raw const bad_controls, &raw mut demand) },
        BridgeStatus::Invalid.as_i32()
    );

    let mut bad_panic = test_capacity();
    bad_panic.shutdown_panic_bytes = 0;
    assert_eq!(
        unsafe { effect_otel_query_demand(&raw const bad_panic, &raw mut demand) },
        BridgeStatus::Invalid.as_i32()
    );

    let mut bad_diag = test_capacity();
    bad_diag.diagnostic_message_bytes = 0;
    assert_eq!(
        unsafe { effect_otel_query_demand(&raw const bad_diag, &raw mut demand) },
        BridgeStatus::Invalid.as_i32()
    );

    // 2. Accept exact minimal floors: `controls_frames = MIN_CONTROL_FRAMES`,
    //    `shutdown_panic_bytes = 1`, `diagnostic_message_bytes = 1`, `diagnostic_snapshots = 1`,
    //    `parker_slots = 1`, `blocking_queue_capacity = 1`, `blocking_workers = 1`,
    //    `context_slots = 1`, and empty `scope_name` at 100% exact demand!
    let mut min_cap = test_capacity();
    min_cap.spans = 1;
    min_cap.controls_frames = MIN_CONTROL_FRAMES;
    min_cap.shutdown_panic_bytes = 1;
    min_cap.diagnostic_message_bytes = 1;
    min_cap.diagnostic_entries = 1;
    min_cap.diagnostic_snapshots = 1;
    min_cap.lifecycle_additional_observers = 0;
    min_cap.parker_slots = 1;
    min_cap.blocking_queue_capacity = 1;
    min_cap.blocking_workers = 1;
    min_cap.context_slots = 1;
    assert_eq!(
        unsafe { effect_otel_query_demand(&raw const min_cap, &raw mut demand) },
        BridgeStatus::Ok.as_i32()
    );
    let exact_budget = exact_budget_from_demand(demand);
    let limits = test_limits(OTEL_PROVIDER_IN_MEMORY);
    let empty_scope = MojoSlice::from_bytes(b"");
    let svc = MojoSlice::from_bytes(b"min-floor-svc");

    // 3. Reject every zero `max_*_per_*` span limit explicitly (no silent `128` override!).
    let zero_cases = [
        COtelExportLimits {
            max_events_per_span: 0,
            ..limits
        },
        COtelExportLimits {
            max_attributes_per_span: 0,
            ..limits
        },
        COtelExportLimits {
            max_links_per_span: 0,
            ..limits
        },
        COtelExportLimits {
            max_attributes_per_event: 0,
            ..limits
        },
        COtelExportLimits {
            max_attributes_per_link: 0,
            ..limits
        },
    ];
    for bad_lim in zero_cases {
        let (vt, state) = make_vtable(exact_budget.total_segment_bytes);
        let mut status = 0_i32;
        let handle = unsafe {
            effect_otel_create(
                &raw const vt,
                &raw const exact_budget,
                &raw const min_cap,
                &raw const bad_lim,
                &raw const empty_scope,
                &raw const svc,
                &raw mut status,
            )
        };
        assert!(handle.is_null());
        assert_eq!(status, BridgeStatus::Config.as_i32());
        assert!(state.dropped.load(Ordering::SeqCst));
        assert_eq!(state.active_slabs.load(Ordering::SeqCst), 0);
    }

    // 4. Create & run a full span + close cycle at exact minimal floors (`controls_frames = MIN_CONTROL_FRAMES`,
    //    `shutdown_panic_bytes = 1`, `diagnostic_message_bytes = 1`) and verify 0 leaked slabs!
    let (vt, state) = make_vtable(exact_budget.total_segment_bytes);
    let mut status = 0_i32;
    let handle = unsafe {
        effect_otel_create(
            &raw const vt,
            &raw const exact_budget,
            &raw const min_cap,
            &raw const limits,
            &raw const empty_scope,
            &raw const svc,
            &raw mut status,
        )
    };
    assert!(
        !handle.is_null(),
        "minimal exact floor create failed: status={status}"
    );
    assert_eq!(status, BridgeStatus::Ok.as_i32());

    let mut mem = COtelMemoryReport::default();
    assert_eq!(
        unsafe { effect_otel_memory_usage(handle, &raw mut mem) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(mem.active_control_frames, ACTIVE_STANDALONE_CONTROL_FRAMES);

    let span_name = MojoSlice::from_bytes(b"min.floor.span");
    let mut span_h = 0_u64;
    assert_eq!(
        unsafe {
            effect_otel_span_start(
                handle,
                &raw const span_name,
                0,
                0,
                ptr::null(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                &raw mut span_h,
                ptr::null_mut(),
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe { effect_otel_span_finish(handle, span_h, 0, 0) },
        BridgeStatus::Ok.as_i32()
    );
    let mut report = COtelLifecycleReport::default();
    assert_eq!(
        unsafe { effect_otel_providers_close(handle, 1, &raw mut report) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(report.closed, 1);
    assert_eq!(report.failure_count, 0);

    unsafe { effect_otel_destroy(handle) };
    assert!(state.dropped.load(Ordering::SeqCst));
    assert_eq!(state.active_slabs.load(Ordering::SeqCst), 0);
    assert_eq!(state.active_bytes.load(Ordering::SeqCst), 0);
}

#[test]
fn explicit_config_fields_span_level_and_regional_context_pool_bounds() {
    let base_cap = test_capacity();
    let mut demand = COtelDemand::default();

    // 1. Reject every zero/undersized explicit consumer capacity field (zero hidden defaults!).
    let invalid_caps = [
        COtelCapacity {
            diagnostic_snapshots: 0,
            ..base_cap
        },
        COtelCapacity {
            shutdown_worker_stack_bytes: 0,
            ..base_cap
        },
        COtelCapacity {
            parker_slots: 0,
            ..base_cap
        },
        COtelCapacity {
            run_frame_size: 0,
            ..base_cap
        },
        COtelCapacity {
            run_frame_size: min_run_frame_bytes().saturating_sub(1),
            ..base_cap
        },
        COtelCapacity {
            blocking_queue_capacity: 0,
            ..base_cap
        },
        COtelCapacity {
            blocking_workers: 0,
            ..base_cap
        },
        COtelCapacity {
            context_slots: 0,
            ..base_cap
        },
    ];
    for bad in invalid_caps {
        assert_eq!(
            unsafe { effect_otel_query_demand(&raw const bad, &raw mut demand) },
            BridgeStatus::Invalid.as_i32()
        );
    }

    // 2. Reject invalid span_level (0, 6) and zero max_export_timeout_ms / max_concurrent_exports.
    let mut cap = base_cap;
    cap.context_slots = 2;
    assert_eq!(
        unsafe { effect_otel_query_demand(&raw const cap, &raw mut demand) },
        BridgeStatus::Ok.as_i32()
    );
    let exact_budget = exact_budget_from_demand(demand);
    let scope = MojoSlice::from_bytes(b"explicit.scope");
    let svc = MojoSlice::from_bytes(b"explicit.svc");

    for bad_level in [0_u8, 6_u8] {
        let mut bad_limits = test_limits(OTEL_PROVIDER_NOOP);
        bad_limits.span_level = bad_level;
        let (vt, state) = make_vtable(exact_budget.total_segment_bytes);
        let mut status = 0;
        let h = unsafe {
            effect_otel_create(
                &raw const vt,
                &raw const exact_budget,
                &raw const cap,
                &raw const bad_limits,
                &raw const scope,
                &raw const svc,
                &raw mut status,
            )
        };
        assert!(h.is_null());
        assert_eq!(status, BridgeStatus::Config.as_i32());
        assert!(state.dropped.load(Ordering::SeqCst));
        assert_eq!(state.active_slabs.load(Ordering::SeqCst), 0);
    }

    let bad_batch_limits = [
        COtelExportLimits {
            max_export_timeout_ms: 0,
            ..test_limits(OTEL_PROVIDER_PREPARED_EXPORT)
        },
        COtelExportLimits {
            max_concurrent_exports: 0,
            ..test_limits(OTEL_PROVIDER_PREPARED_EXPORT)
        },
    ];
    for bad_limits in bad_batch_limits {
        let (vt, state) = make_vtable(exact_budget.total_segment_bytes);
        let mut status = 0;
        let h = unsafe {
            effect_otel_create(
                &raw const vt,
                &raw const exact_budget,
                &raw const cap,
                &raw const bad_limits,
                &raw const scope,
                &raw const svc,
                &raw mut status,
            )
        };
        assert!(h.is_null());
        assert_eq!(status, OTEL_ERR_EXPORT_CONFIG_BATCH);
        assert!(state.dropped.load(Ordering::SeqCst));
        assert_eq!(state.active_slabs.load(Ordering::SeqCst), 0);
    }

    // 3. Accept all 5 explicit span levels and verify regional OtelContextPool ceiling & reclamation.
    for level in [
        OTEL_SPAN_LEVEL_TRACE,
        OTEL_SPAN_LEVEL_DEBUG,
        OTEL_SPAN_LEVEL_INFO,
        OTEL_SPAN_LEVEL_WARN,
        OTEL_SPAN_LEVEL_ERROR,
    ] {
        let mut limits = test_limits(OTEL_PROVIDER_NOOP);
        limits.span_level = level;
        let (vt, state) = make_vtable(exact_budget.total_segment_bytes);
        let mut status = 0;
        let handle = unsafe {
            effect_otel_create(
                &raw const vt,
                &raw const exact_budget,
                &raw const cap,
                &raw const limits,
                &raw const scope,
                &raw const svc,
                &raw mut status,
            )
        };
        assert!(
            !handle.is_null(),
            "span_level {level} create failed: {status}"
        );
        if level == OTEL_SPAN_LEVEL_INFO {
            let mut st1 = 0;
            let c1 = unsafe { effect_otel_context_empty(handle, &raw mut st1) };
            assert!(!c1.is_null());
            assert_eq!(st1, BridgeStatus::Ok.as_i32());

            let mut st2 = 0;
            let c2 = unsafe { effect_otel_context_clone(handle, c1, &raw mut st2) };
            assert!(!c2.is_null());
            assert_eq!(st2, BridgeStatus::Ok.as_i32());

            // 3rd regional context exceeds context_slots == 2 -> MemoryNoSlot!
            let mut st3 = 0;
            let c3 = unsafe { effect_otel_context_empty(handle, &raw mut st3) };
            assert!(c3.is_null());
            assert_eq!(st3, BridgeStatus::MemoryNoSlot.as_i32());

            // Releasing c1 frees its slot for reuse!
            unsafe { effect_otel_context_destroy(handle, c1) };
            let mut st4 = 0;
            let c4 = unsafe { effect_otel_context_clone(handle, c2, &raw mut st4) };
            assert!(!c4.is_null());
            assert_eq!(st4, BridgeStatus::Ok.as_i32());

            unsafe {
                effect_otel_context_destroy(handle, c2);
                effect_otel_context_destroy(handle, c4);
            }
        }
        unsafe { effect_otel_destroy(handle) };
        assert!(state.dropped.load(Ordering::SeqCst));
        assert_eq!(state.active_slabs.load(Ordering::SeqCst), 0);
        assert_eq!(state.active_bytes.load(Ordering::SeqCst), 0);
    }
}
