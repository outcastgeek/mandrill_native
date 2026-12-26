//! Thin C-ABI exports for Phase R10 `crates/effect` regional `Prepared*` concurrency,
//! pub/sub, callback pub/sub, watch, semaphore, gate, partitioned semaphore, deferred,
//! latch, atomic/synchronized/subscription refs, scoped `Pool`, `PreparedStream`,
//! `HttpTransport` settlement/loopback, and outbound `WebSocketTransport` client.
//!
//! Note: `mandrill_effect_http_client_{submit,take_response,release}` remain exported from
//! `c_api_core.rs` and delegate to `rt.effect_transport`.

use crate::abi::{
    MandrillBorrowedSlice, MandrillHeaderPair, MandrillRuntime, MandrillStatus, MandrillSubsystem,
};
use crate::effect_concurrency::{
    CallbackPubSubCreateSpec, DeferredTakeOutcome, EffectConcurrencyState, PubSubCreateSpec,
    PubSubTakeOutcome,
};
use crate::effect_transport::{HttpSettleSpec, WsClientConnectSpec, WsRecvOutcome};
use crate::ffi::{
    BridgeResult, read_bytes, read_slice, read_slice_utf8, read_utf8, run_ffi_rt, write_out_bytes,
    write_out_scalar, write_out_str,
};

unsafe fn write_opt_scalar<T>(out: *mut T, value: T) {
    if !out.is_null() {
        // SAFETY: non-null writable pointer guaranteed by caller.
        unsafe { out.write(value) };
    }
}

unsafe fn read_borrowed_byte_slices<'a>(
    ptr: *const MandrillBorrowedSlice,
    count: usize,
) -> BridgeResult<Vec<&'a [u8]>> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err((MandrillStatus::InvalidArg, "null MandrillBorrowedSlice array"));
    }
    // SAFETY: caller guarantees `ptr..count` is readable for `'a`.
    let raw = unsafe { core::slice::from_raw_parts(ptr, count) };
    let mut out = Vec::with_capacity(count);
    for &sl in raw {
        // SAFETY: slice descriptor valid for `'a`.
        let bytes = unsafe { read_slice(sl) }.map_err(|st| (st, "invalid borrowed byte slice"))?;
        out.push(bytes);
    }
    Ok(out)
}

unsafe fn read_borrowed_utf8_slices<'a>(
    ptr: *const MandrillBorrowedSlice,
    count: usize,
) -> BridgeResult<Vec<&'a str>> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err((MandrillStatus::InvalidArg, "null UTF-8 MandrillBorrowedSlice array"));
    }
    // SAFETY: caller guarantees `ptr..count` is readable for `'a`.
    let raw = unsafe { core::slice::from_raw_parts(ptr, count) };
    let mut out = Vec::with_capacity(count);
    for &sl in raw {
        // SAFETY: slice descriptor valid for `'a`.
        let s = unsafe { read_slice_utf8(sl) }.map_err(|st| (st, "invalid borrowed UTF-8 slice"))?;
        out.push(s);
    }
    Ok(out)
}

unsafe fn read_header_pairs<'a>(
    ptr: *const MandrillHeaderPair,
    count: usize,
) -> BridgeResult<Vec<(&'a str, &'a str)>> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err((MandrillStatus::InvalidArg, "null MandrillHeaderPair array"));
    }
    // SAFETY: caller guarantees `ptr..count` is readable for `'a`.
    let raw = unsafe { core::slice::from_raw_parts(ptr, count) };
    let mut out = Vec::with_capacity(count);
    for &pair in raw {
        // SAFETY: header name slice valid for `'a`.
        let k = unsafe { read_slice_utf8(pair.name) }
            .map_err(|st| (st, "invalid UTF-8 header name"))?;
        // SAFETY: header value slice valid for `'a`.
        let v = unsafe { read_slice_utf8(pair.value) }
            .map_err(|st| (st, "invalid UTF-8 header value"))?;
        out.push((k, v));
    }
    Ok(out)
}

// ===========================================================================
// 1. `PreparedQueue<Vec<u8>>`
// ===========================================================================

/// Create a regional `PreparedQueue<Vec<u8>>` (`capacity == 0` selects `Rendezvous`).
///
/// # Safety
/// `runtime` and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_queue_create(
    runtime: *mut MandrillRuntime,
    capacity: usize,
    producers: usize,
    takers: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt
                .effect_concurrency
                .queue_create(capacity, producers, takers)?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Offer a byte payload onto `PreparedQueue` `id` (`timeout_ms == 0` is non-blocking poll).
///
/// # Safety
/// `runtime` and `data_ptr..data_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_queue_offer(
    runtime: *mut MandrillRuntime,
    id: u64,
    data_ptr: *const u8,
    data_len: usize,
    timeout_ms: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let bytes = read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid queue data"))?;
            rt.effect_concurrency
                .queue_offer(rt, id, bytes.to_vec(), timeout_ms)
        })
    }
}

/// Take the next byte payload from `PreparedQueue` `id` (lossless two-phase sizing).
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_queue_take(
    runtime: *mut MandrillRuntime,
    id: u64,
    timeout_ms: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_len.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_len pointer"));
            }
            let bytes = rt
                .effect_concurrency
                .queue_take(rt, id, timeout_ms, out_cap)?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "queue_take output buffer underbudget"))
        })
    }
}

/// Read current queued item count on `PreparedQueue` `id`.
///
/// # Safety
/// `runtime` and `out_size` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_queue_size(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_size: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let size = rt.effect_concurrency.queue_size(id)?;
            write_out_scalar(out_size, size).map_err(|st| (st, "null out_size pointer"))
        })
    }
}

/// Rearm a closed, drained, quiescent `PreparedQueue` `id` without allocating.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_queue_rearm(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.queue_rearm(id)
        })
    }
}

/// Shut down `PreparedQueue` `id` (`mode`: `0 = Drain`, `1 = Discard`).
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_queue_shutdown(
    runtime: *mut MandrillRuntime,
    id: u64,
    mode: u32,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.queue_shutdown(id, mode)
        })
    }
}

/// Destroy `PreparedQueue` `id` and close its sealed regional `Memory`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_queue_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.queue_destroy(id)
        })
    }
}

// ===========================================================================
// 2. `PreparedPubSub<Vec<u8>>` & `PreparedCallbackPubSub<Vec<u8>>`
// ===========================================================================

/// Create a regional `PreparedPubSub<Vec<u8>>` (`overflow_raw`: `0=Backpressure`, `1=DropNewest`, `2=DropOldest`).
///
/// # Safety
/// `runtime` and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pubsub_create(
    runtime: *mut MandrillRuntime,
    capacity: usize,
    overflow_raw: u32,
    replay_len: usize,
    retain_current: u32,
    publishers: usize,
    subscribers: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt.effect_concurrency.pubsub_create(PubSubCreateSpec {
                capacity,
                overflow_raw,
                replay_len,
                retain_current: retain_current != 0,
                publishers,
                subscribers,
            })?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Attach a regional `PreparedSubscription` to `PreparedPubSub` `id`.
///
/// # Safety
/// `runtime` and `out_sub_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pubsub_subscribe(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_sub_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let sub_id = rt.effect_concurrency.pubsub_subscribe(id)?;
            write_out_scalar(out_sub_id, sub_id).map_err(|st| (st, "null out_sub_id pointer"))
        })
    }
}

/// Subscribe and read retained current value atomically from `PreparedPubSub` `id`.
/// On output buffer underbudget, closes the transient subscription before returning so probe retries leak zero slots.
///
/// # Safety
/// `runtime`, output buffer pointers, and `out_sub_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pubsub_subscribe_current(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_sub_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_len.is_null() || out_sub_id.is_null() {
                return Err((MandrillStatus::InvalidArg, "null output pointer in subscribe_current"));
            }
            let (bytes, sub_id) = rt.effect_concurrency.pubsub_subscribe_current(id)?;
            if let Err(st) = write_out_bytes(&bytes, out_ptr, out_cap, out_len) {
                let _ = rt.effect_concurrency.pubsub_sub_close(sub_id);
                return Err((st, "pubsub_subscribe_current output underbudget"));
            }
            write_out_scalar(out_sub_id, sub_id).map_err(|st| (st, "null out_sub_id pointer"))
        })
    }
}

/// Publish bytes through `PreparedPubSub` `id` (`out_delivered` and `out_dropped` may be null).
///
/// # Safety
/// `runtime`, `data_ptr..data_len`, and non-null out pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pubsub_publish(
    runtime: *mut MandrillRuntime,
    id: u64,
    data_ptr: *const u8,
    data_len: usize,
    timeout_ms: u64,
    out_delivered: *mut usize,
    out_dropped: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let bytes = read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid pubsub data"))?;
            let (delivered, dropped) =
                rt.effect_concurrency
                    .pubsub_publish(rt, id, bytes.to_vec(), timeout_ms)?;
            write_opt_scalar(out_delivered, delivered);
            write_opt_scalar(out_dropped, dropped);
            Ok(())
        })
    }
}

/// Take the next event from `PreparedSubscription` `sub_id` (`out_kind`: `0=Item`, `1=Lagged`, `2=End`).
///
/// # Safety
/// `runtime`, `out_kind`, `out_len`, and buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pubsub_sub_take(
    runtime: *mut MandrillRuntime,
    sub_id: u64,
    timeout_ms: u64,
    out_kind: *mut u32,
    out_lagged: *mut usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_kind.is_null() || out_len.is_null() {
                return Err((MandrillStatus::InvalidArg, "null output pointer in pubsub_sub_take"));
            }
            match rt
                .effect_concurrency
                .pubsub_sub_take(rt, sub_id, timeout_ms, out_cap)?
            {
                PubSubTakeOutcome::Item(bytes) => {
                    write_out_scalar(out_kind, 0).map_err(|st| (st, "null out_kind"))?;
                    write_opt_scalar(out_lagged, 0);
                    write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                        .map_err(|st| (st, "pubsub_sub_take output buffer underbudget"))
                }
                PubSubTakeOutcome::Lagged(n) => {
                    write_out_scalar(out_kind, 1).map_err(|st| (st, "null out_kind"))?;
                    write_opt_scalar(out_lagged, n);
                    write_out_scalar(out_len, 0).map_err(|st| (st, "null out_len"))
                }
                PubSubTakeOutcome::End => {
                    write_out_scalar(out_kind, 2).map_err(|st| (st, "null out_kind"))?;
                    write_opt_scalar(out_lagged, 0);
                    write_out_scalar(out_len, 0).map_err(|st| (st, "null out_len"))
                }
            }
        })
    }
}

/// Close and release `PreparedSubscription` `sub_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pubsub_sub_close(
    runtime: *mut MandrillRuntime,
    sub_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.pubsub_sub_close(sub_id)
        })
    }
}

/// Shut down `PreparedPubSub` `id` (`mode`: `0=Drain`, `1=Discard`; `out_first` may be null).
///
/// # Safety
/// `runtime` and optional `out_first` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pubsub_shutdown(
    runtime: *mut MandrillRuntime,
    id: u64,
    mode: u32,
    out_first: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let first = rt.effect_concurrency.pubsub_shutdown(id, mode)?;
            write_opt_scalar(out_first, u32::from(first));
            Ok(())
        })
    }
}

/// Destroy `PreparedPubSub` `id` and close its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pubsub_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.pubsub_destroy(id)
        })
    }
}

/// Create a regional non-blocking `PreparedCallbackPubSub<Vec<u8>>`
/// (`overflow_raw`: `0=DropNewest`, `1=DropOldest`; `contention_raw`: `0=DropNewest`, `1=Reject`).
///
/// # Safety
/// `runtime` and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_callback_pubsub_create(
    runtime: *mut MandrillRuntime,
    capacity: usize,
    overflow_raw: u32,
    replay_len: usize,
    contention_raw: u32,
    subscribers: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt
                .effect_concurrency
                .callback_pubsub_create(CallbackPubSubCreateSpec {
                    capacity,
                    overflow_raw,
                    replay_len,
                    contention_raw,
                    subscribers,
                })?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Non-blocking publish onto `PreparedCallbackPubSub` `id`
/// (`out_status`: `0=Accepted`, `1=DroppedFull`, `2=DroppedContended`, `3=Closed`).
///
/// # Safety
/// `runtime`, `data_ptr..data_len`, `out_status`, and optional counters must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_callback_pubsub_try_publish(
    runtime: *mut MandrillRuntime,
    id: u64,
    data_ptr: *const u8,
    data_len: usize,
    out_status: *mut u32,
    out_delivered: *mut usize,
    out_dropped: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let bytes =
                read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid callback pubsub data"))?;
            let (status_code, delivered, dropped) = rt
                .effect_concurrency
                .callback_pubsub_try_publish(id, bytes.to_vec())?;
            write_out_scalar(out_status, status_code)
                .map_err(|st| (st, "null out_status pointer"))?;
            write_opt_scalar(out_delivered, delivered);
            write_opt_scalar(out_dropped, dropped);
            Ok(())
        })
    }
}

/// Attach a `PreparedSubscription` to `PreparedCallbackPubSub` `id` (readable via `mandrill_effect_pubsub_sub_take`).
///
/// # Safety
/// `runtime` and `out_sub_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_callback_pubsub_subscribe(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_sub_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let sub_id = rt.effect_concurrency.callback_pubsub_subscribe(id)?;
            write_out_scalar(out_sub_id, sub_id).map_err(|st| (st, "null out_sub_id pointer"))
        })
    }
}

/// Destroy `PreparedCallbackPubSub` `id` and close its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_callback_pubsub_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.callback_pubsub_destroy(id)
        })
    }
}

// ===========================================================================
// 3. `PreparedWatchPool<Vec<u8>>`
// ===========================================================================

/// Create a regional `PreparedWatchPool<Vec<u8>>` watch channel with initial bytes.
///
/// # Safety
/// `runtime`, `init_ptr..init_len`, and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_watch_create(
    runtime: *mut MandrillRuntime,
    receivers: usize,
    versions: usize,
    init_ptr: *const u8,
    init_len: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let initial =
                read_bytes(init_ptr, init_len).map_err(|st| (st, "invalid watch initial bytes"))?;
            let id = rt
                .effect_concurrency
                .watch_create(receivers, versions, initial.to_vec())?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Publish the next retained version on `PreparedWatch` `id`.
///
/// # Safety
/// `runtime` and `data_ptr..data_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_watch_publish(
    runtime: *mut MandrillRuntime,
    id: u64,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let bytes = read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid watch data"))?;
            rt.effect_concurrency.watch_publish(id, bytes.to_vec())
        })
    }
}

/// Borrow and mark-seen the latest bytes from `PreparedWatch` `id`.
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_watch_borrow(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let bytes = rt.effect_concurrency.watch_borrow(id)?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "watch_borrow output buffer underbudget"))
        })
    }
}

/// Wait for an unseen version on `PreparedWatch` `id` (`timeout_ms == 0` is immediate poll).
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_watch_changed(
    runtime: *mut MandrillRuntime,
    id: u64,
    timeout_ms: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.watch_changed(rt, id, timeout_ms)
        })
    }
}

/// Destroy `PreparedWatch` `id` and close its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_watch_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.watch_destroy(id)
        })
    }
}

// ===========================================================================
// 4. `PreparedSemaphore` & `PreparedGate`
// ===========================================================================

/// Create a regional `PreparedSemaphore`.
///
/// # Safety
/// `runtime` and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_semaphore_create(
    runtime: *mut MandrillRuntime,
    capacity: usize,
    initial: usize,
    waiters: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt
                .effect_concurrency
                .semaphore_create(capacity, initial, waiters)?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Read available permits on `PreparedSemaphore` `id`.
///
/// # Safety
/// `runtime` and `out_available` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_semaphore_available(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_available: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let avail = rt.effect_concurrency.semaphore_available(id)?;
            write_out_scalar(out_available, avail)
                .map_err(|st| (st, "null out_available pointer"))
        })
    }
}

/// Try non-blocking acquisition of `count` permits (`*out_permit_id = 0` when unavailable).
///
/// # Safety
/// `runtime` and `out_permit_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_semaphore_try_acquire(
    runtime: *mut MandrillRuntime,
    id: u64,
    count: usize,
    out_permit_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let permit_id = rt.effect_concurrency.semaphore_try_acquire(id, count)?;
            write_out_scalar(out_permit_id, permit_id)
                .map_err(|st| (st, "null out_permit_id pointer"))
        })
    }
}

/// Acquire `count` permits asynchronously with timeout (`timeout_ms == 0` polls once).
///
/// # Safety
/// `runtime` and `out_permit_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_semaphore_acquire(
    runtime: *mut MandrillRuntime,
    id: u64,
    count: usize,
    timeout_ms: u64,
    out_permit_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_permit_id.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_permit_id pointer"));
            }
            let permit_id =
                rt.effect_concurrency
                    .semaphore_acquire(rt, id, count, timeout_ms)?;
            write_out_scalar(out_permit_id, permit_id)
                .map_err(|st| (st, "null out_permit_id pointer"))
        })
    }
}

/// Release a permit acquired from `PreparedSemaphore`, `PreparedGate`, or `PreparedPartitionedSemaphore`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_semaphore_permit_release(
    runtime: *mut MandrillRuntime,
    permit_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.semaphore_permit_release(permit_id)
        })
    }
}

/// Add `count` permits back to `PreparedSemaphore` `id` within capacity.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_semaphore_add_permits(
    runtime: *mut MandrillRuntime,
    id: u64,
    count: usize,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.semaphore_add_permits(id, count)
        })
    }
}

/// Close `PreparedSemaphore` `id` (`out_first` may be null).
///
/// # Safety
/// `runtime` and optional `out_first` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_semaphore_close(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_first: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let first = rt.effect_concurrency.semaphore_close(id)?;
            write_opt_scalar(out_first, u32::from(first));
            Ok(())
        })
    }
}

/// Destroy `PreparedSemaphore` `id` and close its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_semaphore_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.semaphore_destroy(id)
        })
    }
}

/// Create a regional single-permit `PreparedGate`.
///
/// # Safety
/// `runtime` and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_gate_create(
    runtime: *mut MandrillRuntime,
    waiters: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt.effect_concurrency.gate_create(waiters)?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Enter `PreparedGate` `id`, returning a permit handle released via `mandrill_effect_semaphore_permit_release`.
///
/// # Safety
/// `runtime` and `out_permit_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_gate_enter(
    runtime: *mut MandrillRuntime,
    id: u64,
    timeout_ms: u64,
    out_permit_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_permit_id.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_permit_id pointer"));
            }
            let permit_id = rt.effect_concurrency.gate_enter(rt, id, timeout_ms)?;
            write_out_scalar(out_permit_id, permit_id)
                .map_err(|st| (st, "null out_permit_id pointer"))
        })
    }
}

/// Close `PreparedGate` `id` (`out_first` may be null).
///
/// # Safety
/// `runtime` and optional `out_first` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_gate_close(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_first: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let first = rt.effect_concurrency.gate_close(id)?;
            write_opt_scalar(out_first, u32::from(first));
            Ok(())
        })
    }
}

/// Destroy `PreparedGate` `id` and close its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_gate_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.gate_destroy(id)
        })
    }
}

// ===========================================================================
// 5. `PreparedPartitionedSemaphore<String>`
// ===========================================================================

/// Create a regional `PreparedPartitionedSemaphore<String>`.
///
/// # Safety
/// `runtime` and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_part_sem_create(
    runtime: *mut MandrillRuntime,
    cap_per_part: usize,
    partitions: usize,
    waiters_per_part: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt.effect_concurrency.part_sem_create(
                cap_per_part,
                partitions,
                waiters_per_part,
            )?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Try non-blocking acquisition of `count` permits in partition `key` (`*out_permit_id = 0` when unavailable).
///
/// # Safety
/// `runtime`, `key_ptr..key_len`, and `out_permit_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_part_sem_try_acquire(
    runtime: *mut MandrillRuntime,
    id: u64,
    key_ptr: *const u8,
    key_len: usize,
    count: usize,
    out_permit_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid partition key"))?;
            let permit_id = rt.effect_concurrency.part_sem_try_acquire(id, key, count)?;
            write_out_scalar(out_permit_id, permit_id)
                .map_err(|st| (st, "null out_permit_id pointer"))
        })
    }
}

/// Prune idle partitions from `PreparedPartitionedSemaphore` `id`.
///
/// # Safety
/// `runtime` and `out_pruned` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_part_sem_prune_idle(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_pruned: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let count = rt.effect_concurrency.part_sem_prune_idle(id)?;
            write_out_scalar(out_pruned, count).map_err(|st| (st, "null out_pruned pointer"))
        })
    }
}

/// Close `PreparedPartitionedSemaphore` `id` (`out_first` may be null).
///
/// # Safety
/// `runtime` and optional `out_first` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_part_sem_close(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_first: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let first = rt.effect_concurrency.part_sem_close(id)?;
            write_opt_scalar(out_first, u32::from(first));
            Ok(())
        })
    }
}

/// Destroy `PreparedPartitionedSemaphore` `id` and close its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_part_sem_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.part_sem_destroy(id)
        })
    }
}

// ===========================================================================
// 6. `PreparedDeferred<Vec<u8>, MandrillStatus>` & `PreparedLatch`
// ===========================================================================

/// Create a regional `PreparedDeferred<Vec<u8>, MandrillStatus>`.
///
/// # Safety
/// `runtime` and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_deferred_create(
    runtime: *mut MandrillRuntime,
    listeners: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt.effect_concurrency.deferred_create(listeners)?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Complete `PreparedDeferred` `id` once (`status_code == 0` publishes `Exit::Success(bytes)`).
///
/// # Safety
/// `runtime` and `data_ptr..data_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_deferred_publish(
    runtime: *mut MandrillRuntime,
    id: u64,
    status_code: i32,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let bytes =
                read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid deferred payload"))?;
            rt.effect_concurrency
                .deferred_publish(id, status_code, bytes.to_vec())
        })
    }
}

/// Non-blocking lossless two-phase take from `PreparedDeferred` `id`
/// (`*out_ready == 0` when pending; `*out_ready == 1` when resolved).
///
/// # Safety
/// `runtime`, `out_ready`, `out_status`, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_deferred_try_take(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_ready: *mut u32,
    out_status: *mut i32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_ready.is_null() || out_status.is_null() || out_len.is_null() {
                return Err((MandrillStatus::InvalidArg, "null output pointer in deferred_try_take"));
            }
            match rt.effect_concurrency.deferred_try_take(id, out_cap)? {
                DeferredTakeOutcome::Pending => {
                    write_out_scalar(out_ready, 0).map_err(|st| (st, "null out_ready"))?;
                    write_out_scalar(out_status, 0).map_err(|st| (st, "null out_status"))?;
                    write_out_scalar(out_len, 0).map_err(|st| (st, "null out_len"))
                }
                DeferredTakeOutcome::Ready { status_code, bytes } => {
                    write_out_scalar(out_ready, 1).map_err(|st| (st, "null out_ready"))?;
                    write_out_scalar(out_status, status_code)
                        .map_err(|st| (st, "null out_status"))?;
                    write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                        .map_err(|st| (st, "deferred_try_take output buffer underbudget"))
                }
            }
        })
    }
}

/// Wait for `PreparedDeferred` `id` to complete (non-destructive via `try_share`).
///
/// # Safety
/// `runtime`, `out_status`, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_deferred_wait(
    runtime: *mut MandrillRuntime,
    id: u64,
    timeout_ms: u64,
    out_status: *mut i32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_status.is_null() || out_len.is_null() {
                return Err((MandrillStatus::InvalidArg, "null output pointer in deferred_wait"));
            }
            let (status_code, bytes) =
                rt.effect_concurrency.deferred_wait(rt, id, timeout_ms)?;
            write_out_scalar(out_status, status_code).map_err(|st| (st, "null out_status"))?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "deferred_wait output buffer underbudget"))
        })
    }
}

/// Destroy `PreparedDeferred` `id` and close its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_deferred_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.deferred_destroy(id)
        })
    }
}

/// Create a regional `PreparedLatch` supporting `capacity` concurrent waiters.
///
/// # Safety
/// `runtime` and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_latch_create(
    runtime: *mut MandrillRuntime,
    capacity: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt.effect_concurrency.latch_create(capacity)?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Open `PreparedLatch` `id`, releasing all current and future waiters (`out_first` may be null).
///
/// # Safety
/// `runtime` and optional `out_first` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_latch_open(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_first: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let first = rt.effect_concurrency.latch_open(id)?;
            write_opt_scalar(out_first, u32::from(first));
            Ok(())
        })
    }
}

/// Wait for `PreparedLatch` `id` to open (`timeout_ms == 0` polls once).
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_latch_wait(
    runtime: *mut MandrillRuntime,
    id: u64,
    timeout_ms: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.latch_wait(rt, id, timeout_ms)
        })
    }
}

/// Reset a quiescent `PreparedLatch` `id` back to closed.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_latch_reset(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.latch_reset(id)
        })
    }
}

/// Destroy `PreparedLatch` `id` and close its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_latch_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.latch_destroy(id)
        })
    }
}

// ===========================================================================
// 7. `PreparedAtomicRef`, `PreparedSynchronizedRef`, `PreparedSubscriptionRef`
// ===========================================================================

/// Create a regional `PreparedAtomicRef<Vec<u8>>`.
///
/// # Safety
/// `runtime`, `init_ptr..init_len`, and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_atomic_ref_create(
    runtime: *mut MandrillRuntime,
    init_ptr: *const u8,
    init_len: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let init =
                read_bytes(init_ptr, init_len).map_err(|st| (st, "invalid atomic_ref initial"))?;
            let id = rt.effect_concurrency.atomic_ref_create(init.to_vec())?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Read current bytes from `PreparedAtomicRef` `id`.
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_atomic_ref_get(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let bytes = rt.effect_concurrency.atomic_ref_get(id)?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "atomic_ref_get output buffer underbudget"))
        })
    }
}

/// Replace bytes in `PreparedAtomicRef` `id`.
///
/// # Safety
/// `runtime` and `data_ptr..data_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_atomic_ref_set(
    runtime: *mut MandrillRuntime,
    id: u64,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let bytes =
                read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid atomic_ref data"))?;
            rt.effect_concurrency.atomic_ref_set(id, bytes.to_vec())
        })
    }
}

/// Atomically swap bytes in `PreparedAtomicRef` `id`, writing the previous value to `out_ptr`.
///
/// # Safety
/// `runtime`, `data_ptr..data_len`, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_atomic_ref_swap(
    runtime: *mut MandrillRuntime,
    id: u64,
    data_ptr: *const u8,
    data_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_len.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_len pointer"));
            }
            let bytes =
                read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid atomic_ref swap data"))?;
            let prev = rt
                .effect_concurrency
                .atomic_ref_swap(rt, id, bytes.to_vec())?;
            write_out_bytes(&prev, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "atomic_ref_swap output buffer underbudget"))
        })
    }
}

/// Destroy `PreparedAtomicRef` `id` and close its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_atomic_ref_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.atomic_ref_destroy(id)
        })
    }
}

/// Create a regional `PreparedSynchronizedRef<Vec<u8>>`.
///
/// # Safety
/// `runtime`, `init_ptr..init_len`, and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_sync_ref_create(
    runtime: *mut MandrillRuntime,
    versions: usize,
    waiters: usize,
    init_ptr: *const u8,
    init_len: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let init =
                read_bytes(init_ptr, init_len).map_err(|st| (st, "invalid sync_ref initial"))?;
            let id = rt
                .effect_concurrency
                .sync_ref_create(versions, waiters, init.to_vec())?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Read current version from `PreparedSynchronizedRef` `id`.
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_sync_ref_read(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let bytes = rt.effect_concurrency.sync_ref_read(id)?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "sync_ref_read output buffer underbudget"))
        })
    }
}

/// Serialized update of `PreparedSynchronizedRef` `id`, writing the previous value to `out_ptr`.
///
/// # Safety
/// `runtime`, `data_ptr..data_len`, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_sync_ref_update(
    runtime: *mut MandrillRuntime,
    id: u64,
    data_ptr: *const u8,
    data_len: usize,
    timeout_ms: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_len.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_len pointer"));
            }
            let bytes =
                read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid sync_ref update data"))?;
            let prev = rt
                .effect_concurrency
                .sync_ref_update(rt, id, bytes.to_vec(), timeout_ms)?;
            write_out_bytes(&prev, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "sync_ref_update output buffer underbudget"))
        })
    }
}

/// Destroy `PreparedSynchronizedRef` `id` and close its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_sync_ref_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.sync_ref_destroy(id)
        })
    }
}

/// Create a regional `PreparedSubscriptionRef<Vec<u8>>`.
///
/// # Safety
/// `runtime`, `init_ptr..init_len`, and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_sub_ref_create(
    runtime: *mut MandrillRuntime,
    capacity: usize,
    overflow_raw: u32,
    subscribers: usize,
    init_ptr: *const u8,
    init_len: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let init =
                read_bytes(init_ptr, init_len).map_err(|st| (st, "invalid sub_ref initial"))?;
            let id = rt.effect_concurrency.sub_ref_create(
                capacity,
                overflow_raw,
                subscribers,
                init.to_vec(),
            )?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Read current bytes from `PreparedSubscriptionRef` `id`.
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_sub_ref_read(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let bytes = rt.effect_concurrency.sub_ref_read(rt, id)?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "sub_ref_read output buffer underbudget"))
        })
    }
}

/// Update `PreparedSubscriptionRef` `id` and publish to subscribers (`out_delivered`/`out_dropped` may be null).
///
/// # Safety
/// `runtime`, `data_ptr..data_len`, and optional counters must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_sub_ref_set(
    runtime: *mut MandrillRuntime,
    id: u64,
    data_ptr: *const u8,
    data_len: usize,
    timeout_ms: u64,
    out_delivered: *mut usize,
    out_dropped: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let bytes =
                read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid sub_ref set data"))?;
            let (delivered, dropped) =
                rt.effect_concurrency
                    .sub_ref_set(rt, id, bytes.to_vec(), timeout_ms)?;
            write_opt_scalar(out_delivered, delivered);
            write_opt_scalar(out_dropped, dropped);
            Ok(())
        })
    }
}

/// Snapshot current bytes and attach a live `PreparedSubscription` to `PreparedSubscriptionRef` `id`.
///
/// On output buffer underbudget, closes the transient subscription before returning so probe retries leak zero slots.
///
/// # Safety
/// `runtime`, output buffer pointers, and `out_sub_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_sub_ref_subscribe(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_sub_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_len.is_null() || out_sub_id.is_null() {
                return Err((MandrillStatus::InvalidArg, "null output pointer in sub_ref_subscribe"));
            }
            let (bytes, sub_id) = rt.effect_concurrency.sub_ref_subscribe(rt, id)?;
            if let Err(st) = write_out_bytes(&bytes, out_ptr, out_cap, out_len) {
                let _ = rt.effect_concurrency.pubsub_sub_close(sub_id);
                return Err((st, "sub_ref_subscribe output buffer underbudget"));
            }
            write_out_scalar(out_sub_id, sub_id).map_err(|st| (st, "null out_sub_id pointer"))
        })
    }
}

/// Destroy `PreparedSubscriptionRef` `id` and close its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_sub_ref_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.sub_ref_destroy(id)
        })
    }
}

// ===========================================================================
// 8. Scoped `Pool` (`PreparedPoolStorage`) & `PreparedStream`
// ===========================================================================

/// Create a regional scoped `Pool` backed by `PreparedPoolStorage` inside `effect_scope!`.
///
/// # Safety
/// `runtime` and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pool_create(
    runtime: *mut MandrillRuntime,
    capacity: usize,
    idle_ttl_ms: u64,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt
                .effect_concurrency
                .pool_create(rt, capacity, idle_ttl_ms)?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Acquire a `PoolLease` from `Pool` `id` (`out_token` may be null).
///
/// # Safety
/// `runtime`, `out_lease_id`, and optional `out_token` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pool_acquire(
    runtime: *mut MandrillRuntime,
    id: u64,
    out_lease_id: *mut u64,
    out_token: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_lease_id.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_lease_id pointer"));
            }
            let (lease_id, token) = rt.effect_concurrency.pool_acquire(rt, id)?;
            write_out_scalar(out_lease_id, lease_id)
                .map_err(|st| (st, "null out_lease_id pointer"))?;
            write_opt_scalar(out_token, token);
            Ok(())
        })
    }
}

/// Release `PoolLease` `lease_id` back to its owning pool for reuse.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pool_lease_release(
    runtime: *mut MandrillRuntime,
    lease_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.pool_lease_release(rt, lease_id)
        })
    }
}

/// Discard `PoolLease` `lease_id` permanently instead of returning it to the idle queue.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pool_lease_discard(
    runtime: *mut MandrillRuntime,
    lease_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.pool_lease_discard(rt, lease_id)
        })
    }
}

/// Shut down `Pool` `id`, rejecting future acquisitions and disposing idle items.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pool_shutdown(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.pool_shutdown(rt, id)
        })
    }
}

/// Destroy `Pool` `id`, join its owning scope task, and seal/close its backing `Memory`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pool_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_concurrency.pool_destroy(id)
        })
    }
}

/// Rechunk and fold `chunks_ptr..chunk_count` strictly through `PreparedChunkPool`,
/// `PreparedStream::from_iterable`, `PreparedStream::rechunk`, and `PreparedFoldPool`.
///
/// # Safety
/// `runtime`, `chunks_ptr..chunk_count`, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_stream_rechunk_and_fold(
    runtime: *mut MandrillRuntime,
    chunks_ptr: *const MandrillBorrowedSlice,
    chunk_count: usize,
    batch_size: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let chunks = read_borrowed_byte_slices(chunks_ptr, chunk_count)?;
            let folded = EffectConcurrencyState::stream_rechunk_and_fold(rt, &chunks, batch_size)?;
            write_out_bytes(&folded, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "stream_rechunk_and_fold output buffer underbudget"))
        })
    }
}

// ===========================================================================
// 9. `HttpTransport` Settlement / Loopback & Outbound `WebSocketTransport`
// ===========================================================================

/// Inspect a pending outbound `HttpTransport` request as binary packed bytes.
///
/// Includes W3C `traceparent` injected by `effect_otel::PropagatingTransport`:
/// `[u32 method_len][method][u32 url_len][url][packed_headers][u32 body_len][body][u64 synth_req_id]`.
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_http_transport_pending_inspect(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let packed = rt.effect_transport.http_transport_pending_inspect(op_id)?;
            write_out_bytes(&packed, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "http_transport_pending_inspect output buffer underbudget"))
        })
    }
}

/// Settle a pending CL-handled `HttpTransport` operation `op_id` with HTTP status, headers, and body.
///
/// # Safety
/// `runtime`, `headers_ptr..header_count`, and `body_ptr..body_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_http_transport_settle_pending(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    status_code: u16,
    headers_ptr: *const MandrillHeaderPair,
    header_count: usize,
    body_ptr: *const u8,
    body_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let headers = read_header_pairs(headers_ptr, header_count)?;
            let body = read_bytes(body_ptr, body_len).map_err(|st| (st, "invalid HTTP body"))?;
            rt.effect_transport.http_transport_settle_pending(
                op_id,
                &HttpSettleSpec {
                    status_code,
                    headers: &headers,
                    body,
                },
            )
        })
    }
}

/// Complete a pending loopback HTTP client op `op_id` from its settled `ServerState` synthetic response.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_http_transport_complete_loopback(
    runtime: *mut MandrillRuntime,
    op_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_transport.http_transport_complete_loopback(rt, op_id)
        })
    }
}

/// Connect an outbound WebSocket client via `effect_socket! { connection; ... }` and
/// `WebSocketTransport` (`ws://loopback/...` or `ws://127.0.0.1:<port>/...` enables loopback echo).
///
/// # Safety
/// `runtime`, `uri_ptr..uri_len`, `subprotocols_ptr..subprotocol_count`, and `out_conn_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_ws_client_connect(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    uri_ptr: *const u8,
    uri_len: usize,
    subprotocols_ptr: *const MandrillBorrowedSlice,
    subprotocol_count: usize,
    max_message_bytes: usize,
    receive_buffer_bytes: usize,
    close_timeout_ms: u64,
    out_conn_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_conn_id.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_conn_id pointer"));
            }
            let uri = read_utf8(uri_ptr, uri_len).map_err(|st| (st, "invalid WebSocket URI"))?;
            let subprotocols = read_borrowed_utf8_slices(subprotocols_ptr, subprotocol_count)?;
            let conn_id = rt.effect_transport.ws_client_connect(
                rt,
                op_id,
                &WsClientConnectSpec {
                    uri,
                    subprotocols: &subprotocols,
                    max_message_bytes,
                    receive_buffer_bytes,
                    close_timeout_ms,
                },
            )?;
            write_out_scalar(out_conn_id, conn_id).map_err(|st| (st, "null out_conn_id pointer"))
        })
    }
}

/// Send a Text (`kind == 0`) or Binary (`kind == 1`) message over outbound `WebSocketConnection` `conn_id`.
///
/// # Safety
/// `runtime` and `data_ptr..data_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_ws_client_send(
    runtime: *mut MandrillRuntime,
    conn_id: u64,
    kind: u32,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let bytes = read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid WS send bytes"))?;
            rt.effect_transport.ws_client_send(rt, conn_id, kind, bytes)
        })
    }
}

/// Receive the next message or close notification from outbound `WebSocketConnection` `conn_id`
/// (`out_kind`: `0=Text`, `1=Binary`, `2=Closed`; lossless two-phase buffer sizing).
///
/// # Safety
/// `runtime`, `out_kind`, `out_len`, optional `out_close_code`, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_ws_client_recv(
    runtime: *mut MandrillRuntime,
    conn_id: u64,
    timeout_ms: u64,
    out_kind: *mut u32,
    out_close_code: *mut u16,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_kind.is_null() || out_len.is_null() {
                return Err((MandrillStatus::InvalidArg, "null output pointer in ws_client_recv"));
            }
            match rt
                .effect_transport
                .ws_client_recv(rt, conn_id, timeout_ms, out_cap)?
            {
                WsRecvOutcome::Text(text) => {
                    write_out_scalar(out_kind, 0).map_err(|st| (st, "null out_kind"))?;
                    write_opt_scalar(out_close_code, 0);
                    write_out_str(&text, out_ptr, out_cap, out_len)
                        .map_err(|st| (st, "ws_client_recv output buffer underbudget"))
                }
                WsRecvOutcome::Binary(bytes) => {
                    write_out_scalar(out_kind, 1).map_err(|st| (st, "null out_kind"))?;
                    write_opt_scalar(out_close_code, 0);
                    write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                        .map_err(|st| (st, "ws_client_recv output buffer underbudget"))
                }
                WsRecvOutcome::Closed {
                    status,
                    description,
                } => {
                    write_out_scalar(out_kind, 2).map_err(|st| (st, "null out_kind"))?;
                    write_opt_scalar(out_close_code, status.unwrap_or(0));
                    write_out_str(&description, out_ptr, out_cap, out_len)
                        .map_err(|st| (st, "ws_client_recv output buffer underbudget"))
                }
            }
        })
    }
}

/// Gracefully close outbound `WebSocketConnection` `conn_id` via `WebSocketConnection::close`.
///
/// # Safety
/// `runtime` and `reason_ptr..reason_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_ws_client_close(
    runtime: *mut MandrillRuntime,
    conn_id: u64,
    code: u16,
    reason_ptr: *const u8,
    reason_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let reason =
                read_utf8(reason_ptr, reason_len).map_err(|st| (st, "invalid WS close reason"))?;
            rt.effect_transport.ws_client_close(rt, conn_id, code, reason)
        })
    }
}

/// Read the negotiated subprotocol from outbound `WebSocketConnection` `conn_id`
/// (`*out_has_proto = 1` when negotiated, `0` when none).
///
/// # Safety
/// `runtime`, optional `out_has_proto`, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_ws_client_subprotocol(
    runtime: *mut MandrillRuntime,
    conn_id: u64,
    out_has_proto: *mut u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_transport.ws_client_subprotocol(conn_id)?.map_or_else(
                || {
                    write_opt_scalar(out_has_proto, 0);
                    write_out_scalar(out_len, 0).map_err(|st| (st, "null out_len pointer"))
                },
                |proto| {
                    write_opt_scalar(out_has_proto, 1);
                    write_out_str(&proto, out_ptr, out_cap, out_len)
                        .map_err(|st| (st, "ws_client_subprotocol output buffer underbudget"))
                },
            )
        })
    }
}

/// Push a peer inbound frame (`kind`: `0=Text`, `1=Binary`, `2=Continuation`, `3=Close`)
/// into outbound `WebSocketConnection` `conn_id` to drive real `effect::websocket` reassembly.
///
/// # Safety
/// `runtime` and `data_ptr..data_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_ws_client_peer_push(
    runtime: *mut MandrillRuntime,
    conn_id: u64,
    kind: u32,
    is_end: u32,
    close_code: u16,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let data = read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid WS peer data"))?;
            rt.effect_transport
                .ws_client_peer_push(conn_id, kind, is_end != 0, close_code, data)
        })
    }
}

/// Release outbound `WebSocketConnection` `conn_id`, running `effect_socket!` disposal and closing memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_ws_client_release(
    runtime: *mut MandrillRuntime,
    conn_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_transport.ws_client_release(rt, conn_id)
        })
    }
}
