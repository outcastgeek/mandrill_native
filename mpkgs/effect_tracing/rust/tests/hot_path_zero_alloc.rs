//! Integration test binary verifying ZERO global heap allocations on the
//! `effect_tracing_span_start`, `effect_tracing_span_finish`, and `effect_tracing_log_emit`
//! hot paths under a custom non-allocating `tracing::Subscriber`.
//!
//! Uses `effect::memory::ProgramAllocator` (ZERO `std::alloc::System`) wrapped in a per-thread
//! call counter strictly in this test binary (`tests/`), never compiled into the library crates.

use core::alloc::{GlobalAlloc, Layout};
use core::cell::Cell;
use core::ffi::c_void;
use core::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use effect::memory::{Bytes, ProgramAllocator};
use effect_tracing_bridge::abi::{
    CTracingCapacity, CTracingDemand, CTracingRecordingStats, CTracingSegmentBudget,
    TRACING_DISPATCH_RECORDING_TEST, TRACING_LEVEL_INFO, TRACING_OUTCOME_SUCCEEDED,
    TRACING_SPAN_LEVEL_DEBUG, TRACING_SPAN_LEVEL_ERROR, TRACING_SPAN_LEVEL_INFO,
    TRACING_SPAN_LEVEL_TRACE, TRACING_SPAN_LEVEL_WARN,
};
use effect_tracing_bridge::mojo_effect_bridge::abi::{
    BridgeStatus, MojoAllocatorVTable, MojoSlice,
};
use effect_tracing_bridge::{
    TracingBridgeHandle, effect_tracing_active_spans, effect_tracing_backend_create,
    effect_tracing_backend_destroy, effect_tracing_log_emit, effect_tracing_query_demand,
    effect_tracing_recording_stats, effect_tracing_span_finish, effect_tracing_span_start,
};
use std::sync::Arc;

thread_local! {
    /// Per-thread counter enabled only during measured hot-path blocks.
    static THREAD_ALLOCS: Cell<Option<usize>> = const { Cell::new(None) };
}

/// Process-bounded global allocator wrapping `effect::memory::ProgramAllocator` with per-thread
/// allocation counting for strict zero-allocation hot-path assertions.
struct CountingProgramAllocator(ProgramAllocator);

// SAFETY: Delegates unchanged layout requests to `ProgramAllocator` while counting per-thread calls.
unsafe impl GlobalAlloc for CountingProgramAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        record_thread_alloc();
        // SAFETY: `GlobalAlloc` guarantees valid non-zero layout.
        unsafe { self.0.alloc(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        // SAFETY: `ptr` and `layout` match a prior `ProgramAllocator::alloc` call.
        unsafe { self.0.dealloc(ptr, layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        record_thread_alloc();
        // SAFETY: `GlobalAlloc` guarantees valid non-zero layout.
        unsafe { self.0.alloc_zeroed(layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        record_thread_alloc();
        // SAFETY: `ptr`, `layout`, and `new_size` satisfy `GlobalAlloc::realloc`.
        unsafe { self.0.realloc(ptr, layout, new_size) }
    }
}

/// Increment the active thread-local allocation counter when a measurement window is active.
fn record_thread_alloc() {
    let _ = THREAD_ALLOCS.try_with(|cell| {
        if let Some(count) = cell.get() {
            cell.set(Some(count.saturating_add(1)));
        }
    });
}

#[global_allocator]
static TEST_ALLOCATOR: CountingProgramAllocator = CountingProgramAllocator(
    ProgramAllocator::with_process_root(Bytes::new(64 * 1024 * 1024)),
);

/// Execute `op` while counting global allocations performed on the current thread.
fn count_allocs<T>(op: impl FnOnce() -> T) -> (T, Option<usize>) {
    THREAD_ALLOCS.with(|cell| cell.set(Some(0)));
    let value = op();
    let count = THREAD_ALLOCS.with(|cell| cell.replace(None));
    (value, count)
}

/// Simulated dedicated consumer segment backed by the bounded `ProgramAllocator` root.
struct SegmentState {
    budget: usize,
    active_bytes: AtomicUsize,
    allocs: AtomicUsize,
    deallocs: AtomicUsize,
    dropped: Arc<AtomicBool>,
}

/// Segment allocator callback drawing from `TEST_ALLOCATOR.0` without touching `THREAD_ALLOCS`.
unsafe extern "C" fn seg_alloc(
    ctx: *mut c_void,
    size: usize,
    align: usize,
    out_err: *mut i32,
) -> *mut u8 {
    // SAFETY: `ctx` points to live `SegmentState`.
    let seg = unsafe { &*ctx.cast::<SegmentState>() };
    let prev = seg.active_bytes.fetch_add(size, Ordering::AcqRel);
    if prev.saturating_add(size) > seg.budget {
        seg.active_bytes.fetch_sub(size, Ordering::AcqRel);
        if !out_err.is_null() {
            unsafe { out_err.write(BridgeStatus::MemoryBudget.as_i32()) };
        }
        return core::ptr::null_mut();
    }
    let Ok(layout) = Layout::from_size_align(size, align) else {
        seg.active_bytes.fetch_sub(size, Ordering::AcqRel);
        return core::ptr::null_mut();
    };
    seg.allocs.fetch_add(1, Ordering::SeqCst);
    // SAFETY: valid non-zero layout from `MojoRegionAllocator`.
    unsafe { TEST_ALLOCATOR.0.alloc(layout) }
}

/// Segment deallocator callback releasing backing slabs back to `TEST_ALLOCATOR.0`.
unsafe extern "C" fn seg_dealloc(ctx: *mut c_void, ptr: *mut u8, size: usize, align: usize) {
    // SAFETY: `ctx` points to live `SegmentState`.
    let seg = unsafe { &*ctx.cast::<SegmentState>() };
    if let Ok(layout) = Layout::from_size_align(size, align) {
        // SAFETY: `ptr` came from `TEST_ALLOCATOR.0.alloc(layout)`.
        unsafe { TEST_ALLOCATOR.0.dealloc(ptr, layout) };
    }
    seg.deallocs.fetch_add(1, Ordering::SeqCst);
    seg.active_bytes.fetch_sub(size, Ordering::AcqRel);
}

/// Segment drop callback verifying zero leaked slabs or bytes.
unsafe extern "C" fn seg_drop_ctx(ctx: *mut c_void) {
    if !ctx.is_null() {
        // SAFETY: sole owner transferred via `Box::into_raw`.
        let seg = unsafe { Box::from_raw(ctx.cast::<SegmentState>()) };
        assert_eq!(seg.active_bytes.load(Ordering::SeqCst), 0);
        assert_eq!(
            seg.allocs.load(Ordering::SeqCst),
            seg.deallocs.load(Ordering::SeqCst)
        );
        seg.dropped.store(true, Ordering::Release);
    }
}

/// Create a bounded `MojoAllocatorVTable` and drop-confirmation flag.
fn make_vtable(budget: usize) -> (MojoAllocatorVTable, Arc<AtomicBool>) {
    let dropped = Arc::new(AtomicBool::new(false));
    let seg = Box::new(SegmentState {
        budget,
        active_bytes: AtomicUsize::new(0),
        allocs: AtomicUsize::new(0),
        deallocs: AtomicUsize::new(0),
        dropped: Arc::clone(&dropped),
    });
    let vtable = MojoAllocatorVTable {
        ctx: Box::into_raw(seg).cast::<c_void>(),
        allocate: seg_alloc,
        deallocate: seg_dealloc,
        drop_ctx: seg_drop_ctx,
    };
    (vtable, dropped)
}

/// Pack key-value pairs into `[key_len][key][val_len][val]` wire bytes.
fn pack_pairs(pairs: &[(&str, &str)]) -> Vec<u8> {
    let mut out = Vec::new();
    for &(k, v) in pairs {
        out.extend_from_slice(&k.len().to_ne_bytes());
        out.extend_from_slice(k.as_bytes());
        out.extend_from_slice(&v.len().to_ne_bytes());
        out.extend_from_slice(v.as_bytes());
    }
    out
}

/// Construct an explicit consumer `CTracingCapacity` for integration tests.
const fn explicit_capacity(
    spans: usize,
    name_bytes: usize,
    annotations: usize,
    annotation_bytes: usize,
    controls_frames: usize,
    span_level: u8,
) -> CTracingCapacity {
    CTracingCapacity {
        spans,
        name_bytes,
        annotations,
        annotation_bytes,
        controls_frames,
        diagnostic_entries: 16,
        diagnostic_message_bytes: 256,
        diagnostic_snapshots: 1,
        span_level,
        pad0: 0,
        pad1: 0,
        pad2: 0,
    }
}

/// Create a recording-subscriber bridge handle sized at its exact demand floor.
fn create_recording_handle(cap: CTracingCapacity) -> (*mut TracingBridgeHandle, Arc<AtomicBool>) {
    let mut demand = CTracingDemand::default();
    assert_eq!(
        unsafe { effect_tracing_query_demand(&raw const cap, &raw mut demand) },
        BridgeStatus::Ok.as_i32()
    );
    let budget = CTracingSegmentBudget {
        total_segment_bytes: demand.min_total_bytes,
        alignment: demand.required_alignment,
        spans_bytes: demand.min_spans_bytes,
        controls_bytes: demand.min_controls_bytes,
    };
    let (vt, dropped) = make_vtable(demand.min_total_bytes);
    let mut status = -1;
    let handle = unsafe {
        effect_tracing_backend_create(
            &raw const vt,
            &raw const budget,
            &raw const cap,
            TRACING_DISPATCH_RECORDING_TEST,
            core::ptr::null(),
            &raw mut status,
        )
    };
    assert_eq!(status, BridgeStatus::Ok.as_i32());
    assert!(!handle.is_null());
    (handle, dropped)
}

/// Execute one nested parent-span + child-span + log + finish cycle on `handle`.
fn run_nested_cycle(
    handle: *const TracingBridgeHandle,
    parent_name: &MojoSlice,
    child_name: &MojoSlice,
    log_msg: &MojoSlice,
    ann_slice: &MojoSlice,
    empty_ann: &MojoSlice,
    round: u64,
) {
    let mut parent_id = 0u64;
    let rc_p = unsafe {
        effect_tracing_span_start(
            handle,
            parent_name,
            0,
            ann_slice,
            1_000 + round,
            &raw mut parent_id,
        )
    };
    assert_eq!(rc_p, BridgeStatus::Ok.as_i32());
    assert_ne!(parent_id, 0);

    let mut child_id = 0u64;
    let rc_c = unsafe {
        effect_tracing_span_start(
            handle,
            child_name,
            parent_id,
            empty_ann,
            2_000 + round,
            &raw mut child_id,
        )
    };
    assert_eq!(rc_c, BridgeStatus::Ok.as_i32());
    assert_ne!(child_id, 0);

    let rc_log = unsafe {
        effect_tracing_log_emit(handle, TRACING_LEVEL_INFO, log_msg, child_id, ann_slice)
    };
    assert_eq!(rc_log, BridgeStatus::Ok.as_i32());

    assert_eq!(
        unsafe {
            effect_tracing_span_finish(
                handle,
                child_id,
                TRACING_OUTCOME_SUCCEEDED,
                0,
                3_000 + round,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe {
            effect_tracing_span_finish(
                handle,
                parent_id,
                TRACING_OUTCOME_SUCCEEDED,
                0,
                4_000 + round,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
}

#[test]
fn hot_path_span_start_finish_and_log_emit_perform_zero_global_heap_allocations() {
    let (_, sanity_allocs) = count_allocs(|| core::hint::black_box(Box::new(42_u64)));
    assert!(sanity_allocs.is_some_and(|count| count >= 1));

    let (handle, dropped) = create_recording_handle(explicit_capacity(
        16,
        64,
        4,
        256,
        4,
        TRACING_SPAN_LEVEL_INFO,
    ));

    let packed = pack_pairs(&[("service", "billing"), ("route", "/charge")]);
    let parent_name = MojoSlice::from_bytes(b"http.request");
    let child_name = MojoSlice::from_bytes(b"sql.query");
    let log_msg = MojoSlice::from_bytes(b"charge persisted");
    let ann_slice = MojoSlice::from_bytes(&packed);
    let empty_ann = MojoSlice::empty();

    // Warm third-party `tracing` callsite registration once before measuring hot path.
    let mut warm_id = 0u64;
    assert_eq!(
        unsafe {
            effect_tracing_span_start(
                handle,
                &raw const parent_name,
                0,
                &raw const ann_slice,
                100,
                &raw mut warm_id,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe {
            effect_tracing_log_emit(
                handle,
                TRACING_LEVEL_INFO,
                &raw const log_msg,
                warm_id,
                &raw const ann_slice,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe { effect_tracing_span_finish(handle, warm_id, TRACING_OUTCOME_SUCCEEDED, 0, 200) },
        BridgeStatus::Ok.as_i32()
    );

    let ((), hot_allocs) = count_allocs(|| {
        for round in 0u64..32 {
            run_nested_cycle(
                handle,
                &parent_name,
                &child_name,
                &log_msg,
                &ann_slice,
                &empty_ann,
                round,
            );
        }
    });

    assert_eq!(
        hot_allocs,
        Some(0),
        "span start/finish/log hot path MUST perform 0 global heap allocations"
    );
    assert_eq!(unsafe { effect_tracing_active_spans(handle) }, 0);

    let mut recorded = CTracingRecordingStats::default();
    assert_eq!(
        unsafe { effect_tracing_recording_stats(handle, &raw mut recorded) },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(recorded.spans_created, 1 + 64);
    assert_eq!(recorded.spans_closed, 1 + 64);
    assert_eq!(recorded.events_emitted, 1 + 32);
    assert_eq!(recorded.parent_links_observed, 1 + 64);

    unsafe { effect_tracing_backend_destroy(handle) };
    assert!(dropped.load(Ordering::Acquire));
}

#[test]
#[allow(clippy::too_many_lines)]
fn max_annotation_pairs_and_cap_refusal_perform_zero_global_heap_allocations() {
    use effect_tracing_bridge::spans::MAX_ANNOTATION_PAIRS;

    let (handle, dropped) = create_recording_handle(explicit_capacity(
        4,
        32,
        MAX_ANNOTATION_PAIRS,
        2048,
        4,
        TRACING_SPAN_LEVEL_INFO,
    ));

    let pairs_64: Vec<(&str, &str)> = (0..MAX_ANNOTATION_PAIRS).map(|_| ("k", "v")).collect();
    let packed_64 = pack_pairs(&pairs_64);
    let mut pairs_65 = pairs_64;
    pairs_65.push(("k", "v"));
    let packed_65 = pack_pairs(&pairs_65);

    let span_name = MojoSlice::from_bytes(b"max.annotations");
    let log_msg = MojoSlice::from_bytes(b"max annotations log");
    let ann_64 = MojoSlice::from_bytes(&packed_64);
    let ann_65 = MojoSlice::from_bytes(&packed_65);

    let mut warm_id = 0u64;
    assert_eq!(
        unsafe {
            effect_tracing_span_start(
                handle,
                &raw const span_name,
                0,
                &raw const ann_64,
                1,
                &raw mut warm_id,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe {
            effect_tracing_log_emit(
                handle,
                TRACING_LEVEL_INFO,
                &raw const log_msg,
                warm_id,
                &raw const ann_64,
            )
        },
        BridgeStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe { effect_tracing_span_finish(handle, warm_id, TRACING_OUTCOME_SUCCEEDED, 0, 2) },
        BridgeStatus::Ok.as_i32()
    );

    let ((), hot_allocs) = count_allocs(|| {
        let mut sid = 0u64;
        assert_eq!(
            unsafe {
                effect_tracing_span_start(
                    handle,
                    &raw const span_name,
                    0,
                    &raw const ann_64,
                    10,
                    &raw mut sid,
                )
            },
            BridgeStatus::Ok.as_i32()
        );
        assert_ne!(sid, 0);
        assert_eq!(
            unsafe {
                effect_tracing_log_emit(
                    handle,
                    TRACING_LEVEL_INFO,
                    &raw const log_msg,
                    sid,
                    &raw const ann_64,
                )
            },
            BridgeStatus::Ok.as_i32()
        );
        let mut refused_sid = 99u64;
        assert_eq!(
            unsafe {
                effect_tracing_span_start(
                    handle,
                    &raw const span_name,
                    0,
                    &raw const ann_65,
                    11,
                    &raw mut refused_sid,
                )
            },
            BridgeStatus::MemoryNoSlot.as_i32()
        );
        assert_eq!(refused_sid, 0);
        assert_eq!(
            unsafe {
                effect_tracing_log_emit(
                    handle,
                    TRACING_LEVEL_INFO,
                    &raw const log_msg,
                    sid,
                    &raw const ann_65,
                )
            },
            BridgeStatus::MemoryNoSlot.as_i32()
        );
        assert_eq!(
            unsafe { effect_tracing_span_finish(handle, sid, TRACING_OUTCOME_SUCCEEDED, 0, 12) },
            BridgeStatus::Ok.as_i32()
        );
    });

    assert_eq!(
        hot_allocs,
        Some(0),
        "64-pair span/log hot path and 65-pair refusal MUST perform 0 global heap allocations"
    );
    assert_eq!(unsafe { effect_tracing_active_spans(handle) }, 0);
    unsafe { effect_tracing_backend_destroy(handle) };
    assert!(dropped.load(Ordering::Acquire));
}

#[test]
fn explicit_span_levels_and_invalid_level_rejection() {
    let mut demand = CTracingDemand::default();
    for bad_level in [0u8, 6u8, u8::MAX] {
        let bad_cap = explicit_capacity(4, 32, 2, 128, 2, bad_level);
        assert_eq!(
            unsafe { effect_tracing_query_demand(&raw const bad_cap, &raw mut demand) },
            BridgeStatus::Config.as_i32()
        );
    }

    for level in [
        TRACING_SPAN_LEVEL_TRACE,
        TRACING_SPAN_LEVEL_DEBUG,
        TRACING_SPAN_LEVEL_INFO,
        TRACING_SPAN_LEVEL_WARN,
        TRACING_SPAN_LEVEL_ERROR,
    ] {
        let (handle, dropped) = create_recording_handle(explicit_capacity(4, 32, 2, 128, 2, level));
        let span_name = MojoSlice::from_bytes(b"explicit.level");
        let empty = MojoSlice::empty();
        let mut sid = 0u64;
        assert_eq!(
            unsafe {
                effect_tracing_span_start(
                    handle,
                    &raw const span_name,
                    0,
                    &raw const empty,
                    1,
                    &raw mut sid,
                )
            },
            BridgeStatus::Ok.as_i32()
        );
        assert_ne!(sid, 0);
        assert_eq!(
            unsafe { effect_tracing_span_finish(handle, sid, TRACING_OUTCOME_SUCCEEDED, 0, 2) },
            BridgeStatus::Ok.as_i32()
        );
        unsafe { effect_tracing_backend_destroy(handle) };
        assert!(dropped.load(Ordering::Acquire));
    }
}
