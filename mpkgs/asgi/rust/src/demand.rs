//! Exact checked lower-bound Rust demand calculator and single-source-of-truth config validator
//! for `asgi_server`.
//!
//! Delegates directly to `crates/effect::*::storage_bytes` / `partition_bytes`,
//! `crates/effect_server::*::partition_demand()`, and `mojo_effect_bridge::allocator` exact
//! layout helpers with ZERO arbitrary byte cushions, ZERO private struct mirrors, ZERO silent
//! config clamps, and ZERO heap fallbacks.
//!
//! This calculator NEVER chooses a consumer's memory budget; it computes the exact minimum
//! physical floor required to validate the consumer's dedicated `AsgiRustSegmentBudget`.

use crate::abi::{
    ASGI_PROTO_HTTP1, ASGI_PROTO_HTTP2, ASGI_PROTO_MASK, AsgiHostCapacities, AsgiRustDemand,
    AsgiStatus, AsgiTokioConfig,
};
use crate::extension_hooks::{AsgiBridgeEnv, AsgiBridgeError};
use crate::host_runner::AsgiRustHost;
use crate::memory_bridge::{
    REGION_BODIES, REGION_BRIDGE, REGION_HOST_META, REGION_PROCESS, REGION_REQUESTS, REGION_TOKIO,
    REGION_WEBSOCKET, plan_layout_in_mojo,
};
use crate::server::{
    HostExecutionCounts, prepared_host_capacity, prepared_request_control_capacity,
};
use crate::tokio_runtime::{
    AsgiRustBlocking, AsgiRustRuntime, AsgiRustTimer, TIMER_CANCEL_LISTENERS,
    blocking_state_layout, host_cancel_listeners, runtime_diagnostic_capacity, timer_state_layout,
};
use crate::ws_bridge::{ws_metadata_capacity, ws_socket_frame_layout};
use effect::memory::{
    Bytes, FramePool, MemoryError, MemoryPolicy, Partition, PreparedMemory, RegionAllocator,
    RegionalOwner, RunFrames,
};
use effect::{
    CleanupFailure, PanicMessageOverflow, PreparedCancellationBank, PreparedCleanupPool,
    PreparedDiagnosticCapacity, PreparedPanicConfig, PreparedPanicPool, PreparedSemaphore,
    ProviderAdmission, WebSocketMetadataMemory,
};
use effect_server::native::bytes::Bytes as NativeBytes;
use effect_server::{
    BodyPolicy, PartitionDemand, PreparedBodyChannelCapacity, PreparedHostCapacity,
    PreparedNativeBytesCapacity, PreparedRequestControlCapacity, PreparedRequestStorageCapacity,
    PreparedRequestStoragePool, PreparedResponseHeadersPool, PreparedServer, WebSocketOptions,
};
use effect_tokio::TokioProviders;
use mojo_effect_bridge::allocator::{
    align_up, allocation_charge, plan_control_layout_in_mojo, regional_node_layout,
    word_allocation_overhead,
};
use mojo_effect_bridge::tokio_runtime::{
    MIN_WORKER_THREADS, SharedTokioHandle, timer_frame_layout,
};
use std::alloc::Layout;
use std::num::NonZeroUsize;

/// Minimum HTTP/1 read buffer size required by `effect_server::host` (`crates/effect_server/src/host.rs`).
pub(crate) const HTTP1_MIN_READ_BUFFER_BYTES: u32 = 8192;
/// Minimum HTTP/2 max frame size per RFC 9113 §4.2.
pub(crate) const HTTP2_MIN_FRAME_BYTES: u32 = 16_384;
/// Maximum HTTP/2 max frame size per RFC 9113 §4.2.
pub(crate) const HTTP2_MAX_FRAME_BYTES: u32 = 16_777_215;
/// Maximum HTTP/2 flow-control window size per RFC 9113 §6.9.1 (`2^31 - 1`).
pub(crate) const HTTP2_MAX_WINDOW_BYTES: u32 = i32::MAX as u32;

/// Concurrent `SharedTokioHandle` regional borrow slots reserved in `REGION_TOKIO` for the 4
/// sibling Rust Effect bridges (`effect_sql`, `effect_otel`, `effect_server_identity`, `effect_server_web`).
const SHARED_TOKIO_BORROW_SLOTS: usize = 4;

/// Map `MemoryError::InvalidLayout` from config validation into `AsgiStatus::Config`, preserving
/// all other `MemoryError` variants via `AsgiStatus::from_memory`.
#[must_use]
pub(crate) const fn map_config_or_memory(err: MemoryError) -> AsgiStatus {
    if matches!(err, MemoryError::InvalidLayout) {
        AsgiStatus::Config
    } else {
        AsgiStatus::from_memory(err)
    }
}

/// Validate every caller-supplied `AsgiTokioConfig` field explicitly (ZERO silent clamps).
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if any required capacity or diagnostic count is invalid,
/// or `MemoryError::ArithmeticOverflow` if a count cannot be represented as `usize`.
pub fn validate_tokio_config(tokio_cfg: &AsgiTokioConfig) -> Result<(), MemoryError> {
    if tokio_cfg.worker_threads < MIN_WORKER_THREADS
        || tokio_cfg.max_blocking_threads == 0
        || tokio_cfg.task_admission_limit == 0
        || tokio_cfg.blocking_admission_limit == 0
    {
        return Err(MemoryError::InvalidLayout);
    }
    let _ = runtime_diagnostic_capacity(tokio_cfg)?;
    let _ =
        usize::try_from(tokio_cfg.worker_threads).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let _ = usize::try_from(tokio_cfg.max_blocking_threads)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let _ = usize::try_from(tokio_cfg.task_admission_limit)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let _ = usize::try_from(tokio_cfg.blocking_admission_limit)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let _ =
        usize::try_from(tokio_cfg.prepared_timers).map_err(|_| MemoryError::ArithmeticOverflow)?;
    Ok(())
}

/// Validate every caller-supplied `AsgiHostCapacities` field explicitly (ZERO silent clamps).
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if any required capacity or protocol bound is invalid,
/// or `MemoryError::ArithmeticOverflow` if a count cannot be represented as `usize`.
pub fn validate_host_capacities(cap: &AsgiHostCapacities) -> Result<(), MemoryError> {
    if cap.max_connections == 0
        || cap.max_concurrent_requests == 0
        || cap.body_frames_per_request == 0
        || cap.max_body_chunk_bytes == 0
        || cap.max_response_header_fields == 0
        || cap.max_response_header_bytes == 0
        || cap.drain_timeout_ms == 0
        || cap.protocols == 0
        || (cap.protocols & !ASGI_PROTO_MASK) != 0
    {
        return Err(MemoryError::InvalidLayout);
    }
    if (cap.native_byte_buffers == 0) != (cap.native_bytes_per_buffer == 0) {
        return Err(MemoryError::InvalidLayout);
    }
    if cap.max_queued_requests > 0 && cap.queue_wait_ms == 0 {
        return Err(MemoryError::InvalidLayout);
    }
    if (cap.protocols & ASGI_PROTO_HTTP1) != 0
        && cap.max_body_chunk_bytes < HTTP1_MIN_READ_BUFFER_BYTES
    {
        return Err(MemoryError::InvalidLayout);
    }
    if (cap.protocols & ASGI_PROTO_HTTP2) != 0 {
        if !(HTTP2_MIN_FRAME_BYTES..=HTTP2_MAX_FRAME_BYTES).contains(&cap.max_body_chunk_bytes) {
            return Err(MemoryError::InvalidLayout);
        }
        let stream_window = u64::from(cap.max_body_chunk_bytes)
            .checked_mul(u64::from(cap.body_frames_per_request))
            .ok_or(MemoryError::InvalidLayout)?;
        if stream_window > u64::from(HTTP2_MAX_WINDOW_BYTES) {
            return Err(MemoryError::InvalidLayout);
        }
        let conn_window = stream_window
            .checked_mul(u64::from(cap.max_concurrent_requests))
            .ok_or(MemoryError::InvalidLayout)?;
        if conn_window > u64::from(HTTP2_MAX_WINDOW_BYTES) {
            return Err(MemoryError::InvalidLayout);
        }
    }
    if cap.enable_websockets != 0
        && cap.max_ws_connections > 0
        && (cap.ws_read_buffer_bytes == 0
            || cap.ws_write_buffer_bytes == 0
            || cap.ws_max_write_buffer_bytes <= cap.ws_write_buffer_bytes
            || cap.ws_max_frame_bytes == 0
            || cap.ws_max_message_bytes == 0)
    {
        return Err(MemoryError::InvalidLayout);
    }
    Ok(())
}

/// Checked sum over a fixed-size slice of byte totals.
fn checked_sum<const N: usize>(items: [usize; N]) -> Result<usize, MemoryError> {
    items.into_iter().try_fold(0usize, |acc, v| {
        acc.checked_add(v).ok_or(MemoryError::ArithmeticOverflow)
    })
}

/// Return the larger of two power-of-two alignment requirements.
const fn combine_align(a: usize, b: usize) -> usize {
    if a >= b { a } else { b }
}

/// Exact worst-case sequential charge for one allocation of `layout` inside a shared
/// `RegionAllocator` partition, accounting for header overhead and inter-block alignment slack.
fn sequential_allocation_charge(layout: Layout) -> Result<Bytes, MemoryError> {
    if layout.size() == 0 {
        return Ok(Bytes::new(0));
    }
    let fresh = allocation_charge(layout)?.get();
    let header = word_allocation_overhead()?.get();
    let block_align = core::mem::align_of::<usize>();
    let eff_align = combine_align(layout.align(), block_align);
    let slack = eff_align
        .checked_sub(block_align)
        .ok_or(MemoryError::InvalidLayout)?;
    let prefix = header
        .checked_add(slack)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let rounded_size =
        align_up(layout.size(), block_align).ok_or(MemoryError::ArithmeticOverflow)?;
    let sequential = prefix
        .checked_add(rounded_size)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(Bytes::new(if fresh > sequential {
        fresh
    } else {
        sequential
    }))
}

/// Exact worst-case sequential per-allocation overhead (charge minus `layout.size()`).
fn sequential_allocation_overhead(layout: Layout) -> Result<Bytes, MemoryError> {
    sequential_allocation_charge(layout)?
        .get()
        .checked_sub(layout.size())
        .map(Bytes::new)
        .ok_or(MemoryError::InvalidLayout)
}

/// Exact sequential partition bytes for a `FramePool` with `count` slots of `layout` and optional
/// `return_listeners`.
fn frame_pool_bytes(
    count: usize,
    layout: Layout,
    return_listeners: usize,
) -> Result<usize, MemoryError> {
    let word = word_allocation_overhead()?;
    let payload = if return_listeners == 0 {
        FramePool::storage_bytes(count, layout)?
    } else {
        FramePool::storage_bytes_with_return_listeners(count, layout, return_listeners)?
    };
    let meta_allocs = 1usize
        .checked_add(usize::from(return_listeners > 0))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let total = payload
        .checked_add(word.checked_mul(meta_allocs)?)?
        .checked_add(sequential_allocation_overhead(layout)?.checked_mul(count)?)?;
    Ok(total.get())
}

/// Exact fresh-partition demand for `REGION_REQUESTS`: `PreparedRequestStoragePool`,
/// `PreparedResponseHeadersPool`, and optional `PreparedSemaphore` request queue.
fn requests_partition_demand(
    reqs: usize,
    queued: usize,
    word: Bytes,
) -> Result<PartitionDemand, MemoryError> {
    let snapshot_slots = PreparedRequestStorageCapacity::builtin_snapshots_for(reqs)?;
    let req_storage =
        PreparedRequestStoragePool::partition_demand(PreparedRequestStorageCapacity {
            requests: reqs,
            snapshots: snapshot_slots,
        })?;
    let resp_headers = PreparedResponseHeadersPool::partition_demand(reqs)?;
    let mut total = req_storage.checked_add(resp_headers)?;
    if queued > 0 {
        // `PreparedSemaphore::prepare` with `waiters > 0` performs 4 word-aligned allocations:
        // `PreparedWaiting` (`FixedVector`) + `Event` (`SlotPool<Listener>` + `SlotPool<EventState>`)
        // + `SlotPool<State>`.
        let queue_bytes =
            PreparedSemaphore::storage_bytes(queued)?.checked_add(word.checked_mul(4)?)?;
        total = total.checked_add(PartitionDemand {
            bytes: queue_bytes,
            alignment: core::mem::align_of::<usize>(),
            allocations: 4,
        })?;
    }
    Ok(total)
}

/// Exact fresh-partition demand for `REGION_BODIES`: `PreparedBodyChannelCapacity` and
/// `PreparedNativeBytesCapacity`.
fn bodies_partition_demand(
    reqs: usize,
    frames_per_req: usize,
    chunk_bytes: usize,
    native_bufs: usize,
    native_bytes_per: usize,
) -> Result<PartitionDemand, MemoryError> {
    let body_policy = BodyPolicy {
        frames: NonZeroUsize::new(frames_per_req).ok_or(MemoryError::InvalidLayout)?,
        chunk_bytes: NonZeroUsize::new(chunk_bytes).ok_or(MemoryError::InvalidLayout)?,
    };
    let channels = PreparedBodyChannelCapacity {
        channels: reqs,
        payloads_per_channel: frames_per_req,
        writers_per_channel: 2,
        blocking_sinks_per_channel: 0,
    }
    .partition_demand(body_policy)?;
    let mut total = channels;
    if native_bufs > 0 && native_bytes_per > 0 {
        let native_bytes = PreparedNativeBytesCapacity {
            buffers: native_bufs,
            bytes_per_buffer: native_bytes_per,
        }
        .partition_demand()?;
        total = total.checked_add(native_bytes)?;
        // Exact per-request regional scratch allocation in `REGION_BODIES` for
        // `SseRecord::prepared_encode` before `PreparedNativeBytesPool::try_copy` (or zero-copy
        // `RegionalSseBytes` ownership).
        let sse_scratch_layout =
            Layout::array::<u8>(native_bytes_per).map_err(|_| MemoryError::InvalidLayout)?;
        let sse_scratch_bytes =
            sequential_allocation_charge(sse_scratch_layout)?.checked_mul(reqs)?;
        total = total.checked_add(PartitionDemand {
            bytes: sse_scratch_bytes,
            alignment: sse_scratch_layout.align(),
            allocations: reqs,
        })?;
    }
    Ok(total)
}

/// Exact sequential partition bytes and required alignment for prepared timers in `REGION_TOKIO`.
fn tokio_timers_demand(timers: usize) -> Result<(usize, usize), MemoryError> {
    if timers == 0 {
        return Ok((0, core::mem::align_of::<usize>()));
    }
    let timer_layout = timer_frame_layout()?;
    let timer_node = regional_node_layout::<AsgiRustTimer>();
    let timer_state = timer_state_layout();
    let align = combine_align(
        combine_align(core::mem::align_of::<usize>(), timer_layout.align()),
        combine_align(timer_node.align(), timer_state.align()),
    );
    let frames = frame_pool_bytes(timers, timer_layout, 0)?;
    let cancels =
        PreparedCancellationBank::detached_partition_bytes(timers, TIMER_CANCEL_LISTENERS)?.get();
    let handles = sequential_allocation_charge(timer_node)?
        .checked_mul(timers)?
        .get();
    let states = sequential_allocation_charge(timer_state)?
        .checked_mul(timers)?
        .get();
    Ok((checked_sum([frames, cancels, handles, states])?, align))
}

/// Exact sequential partition bytes for optional `PreparedDiagnostics` inside `REGION_TOKIO`.
fn diagnostics_partition_bytes(
    diag_cap: Option<PreparedDiagnosticCapacity>,
    word: Bytes,
) -> Result<usize, MemoryError> {
    let Some(diag_cap) = diag_cap else {
        return Ok(0);
    };
    // `PreparedDiagnostics::prepare`: 4 control/table allocations + `snapshots` chunk vectors
    // + `messages` UTF-8 byte buffers (matching `mojo_effect_bridge::tokio_runtime`).
    let msg_layout = Layout::array::<u8>(diag_cap.bytes_per_message.get())
        .map_err(|_| MemoryError::InvalidLayout)?;
    let diag_control_allocs = 4usize
        .checked_add(diag_cap.snapshots.get())
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let diag_msg_overhead =
        sequential_allocation_overhead(msg_layout)?.checked_mul(diag_cap.messages.get())?;
    Ok(diag_cap
        .storage_bytes()?
        .checked_add(word.checked_mul(diag_control_allocs)?)?
        .checked_add(diag_msg_overhead)?
        .get())
}

/// Exact sequential partition bytes and required alignment for `REGION_TOKIO`.
fn tokio_partition_demand(
    tokio_cfg: &AsgiTokioConfig,
    word: Bytes,
) -> Result<(usize, usize), MemoryError> {
    let timers =
        usize::try_from(tokio_cfg.prepared_timers).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let blocking_limit = usize::try_from(tokio_cfg.blocking_admission_limit)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;

    let rt_layout = Layout::new::<tokio::runtime::Runtime>();
    let providers_layout = RegionalOwner::<TokioProviders, RegionAllocator<'static>>::layout();
    let rt_node_layout = regional_node_layout::<AsgiRustRuntime>();
    let shared_node_layout = regional_node_layout::<SharedTokioHandle>();
    let blocking_node_layout = regional_node_layout::<AsgiRustBlocking>();
    let blocking_state_lay = blocking_state_layout();
    let (timer_bytes, timer_align) = tokio_timers_demand(timers)?;

    let mut align = core::mem::align_of::<usize>();
    for candidate in [
        rt_layout.align(),
        providers_layout.align(),
        rt_node_layout.align(),
        shared_node_layout.align(),
        blocking_node_layout.align(),
        blocking_state_lay.align(),
        timer_align,
    ] {
        align = combine_align(align, candidate);
    }

    let rt_frame_bytes = frame_pool_bytes(1, rt_layout, 0)?;
    // Each `ProviderAdmission::reserve(..., 1)` performs 4 word-aligned allocations:
    // cell slot pool, `Inner` frame, listener pool, and event state pool.
    let admission_bytes = ProviderAdmission::storage_bytes(1)?
        .checked_add(word.checked_mul(4)?)?
        .checked_mul(2)?
        .get();
    let diag_bytes = diagnostics_partition_bytes(runtime_diagnostic_capacity(tokio_cfg)?, word)?;
    let providers_bytes = sequential_allocation_charge(providers_layout)?.get();
    let runtime_handle_bytes = sequential_allocation_charge(rt_node_layout)?.get();
    let shared_handles_bytes = sequential_allocation_charge(shared_node_layout)?
        .checked_mul(SHARED_TOKIO_BORROW_SLOTS)?
        .get();
    let host_cancel_bytes =
        PreparedCancellationBank::detached_partition_bytes(1, host_cancel_listeners(tokio_cfg)?)?
            .get();
    let blocking_handles_bytes = sequential_allocation_charge(blocking_node_layout)?
        .checked_mul(blocking_limit)?
        .get();
    let blocking_states_bytes = sequential_allocation_charge(blocking_state_lay)?
        .checked_mul(blocking_limit)?
        .get();
    let bytes = checked_sum([
        rt_frame_bytes,
        admission_bytes,
        diag_bytes,
        providers_bytes,
        runtime_handle_bytes,
        shared_handles_bytes,
        host_cancel_bytes,
        timer_bytes,
        blocking_handles_bytes,
        blocking_states_bytes,
    ])?;
    Ok((bytes, align))
}

/// Exact fresh-partition bytes and required alignment for `REGION_WEBSOCKET`.
fn websocket_partition_demand(ws_conns: usize, word: Bytes) -> Result<(usize, usize), MemoryError> {
    if ws_conns == 0 {
        return Ok((0, core::mem::align_of::<usize>()));
    }
    let socket_layout = ws_socket_frame_layout();
    let options_layout = RegionalOwner::<WebSocketOptions, RegionAllocator<'static>>::layout();
    let align = combine_align(
        core::mem::align_of::<usize>(),
        combine_align(socket_layout.align(), options_layout.align()),
    );
    // `PreparedSemaphore::prepare` with `waiters == 0` performs 3 word-aligned allocations.
    let sem = PreparedSemaphore::storage_bytes(0)?
        .checked_add(word.checked_mul(3)?)?
        .get();
    let frames = frame_pool_bytes(ws_conns, socket_layout, 0)?;
    let shutdown_cancel = PreparedCancellationBank::detached_partition_bytes(1, ws_conns)?.get();
    // `WebSocketMetadataMemory::prepare` with `ws_metadata_capacity()` performs 3 word-aligned allocs.
    let metadata = WebSocketMetadataMemory::storage_bytes(ws_metadata_capacity())?
        .checked_add(word.checked_mul(3)?)?
        .get();
    let options = sequential_allocation_charge(options_layout)?.get();
    Ok((
        checked_sum([sem, frames, shutdown_cancel, metadata, options])?,
        align,
    ))
}

/// Exact sequential partition bytes and required alignment for `REGION_BRIDGE`.
fn bridge_partition_demand(
    reqs: usize,
    frames_per_req: usize,
    ws_conns: usize,
) -> Result<(usize, usize), MemoryError> {
    let marker_layout = Layout::new::<u64>();
    let host_node = regional_node_layout::<AsgiRustHost>();
    let lease_node = regional_node_layout::<NativeBytes>();
    let multipart_node = regional_node_layout::<crate::input_bridge::MultipartStreamHandle>();
    let align = combine_align(
        core::mem::align_of::<usize>(),
        combine_align(
            marker_layout.align(),
            combine_align(
                host_node.align(),
                combine_align(lease_node.align(), multipart_node.align()),
            ),
        ),
    );
    let bridge_marker_bytes = frame_pool_bytes(1, marker_layout, 0)?;
    let host_handle_bytes = sequential_allocation_charge(host_node)?.get();
    let lease_count = reqs
        .checked_mul(frames_per_req)
        .and_then(|v| v.checked_add(ws_conns))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let foreign_leases_bytes = sequential_allocation_charge(lease_node)?
        .checked_mul(lease_count)?
        .get();
    let multipart_handles_bytes = sequential_allocation_charge(multipart_node)?
        .checked_mul(reqs)?
        .get();
    Ok((
        checked_sum([
            bridge_marker_bytes,
            host_handle_bytes,
            foreign_leases_bytes,
            multipart_handles_bytes,
        ])?,
        align,
    ))
}

/// Exact sequential partition bytes and required alignment for panic diagnostics, shared cleanup
/// config, and prepared scope pools inside `REGION_HOST_META`.
fn host_meta_scope_and_cleanup_demand(
    counts: &HostExecutionCounts,
    word: Bytes,
) -> Result<(usize, usize), MemoryError> {
    // `PreparedPanicPool::prepare`: `2 + slots` word-aligned allocations + `slots` message buffers
    // (`memory.text(region, Bytes::new(0))` allocates 0 bytes when `panic_message_bytes == 0`).
    let panic_overflow = if counts.panic_message_bytes == 0 {
        PanicMessageOverflow::Summary
    } else {
        PanicMessageOverflow::Utf8Prefix
    };
    let panic_msg_overhead = if counts.panic_message_bytes == 0 {
        Bytes::new(0)
    } else {
        let panic_msg_layout = Layout::array::<u8>(counts.panic_message_bytes)
            .map_err(|_| MemoryError::InvalidLayout)?;
        sequential_allocation_overhead(panic_msg_layout)?.checked_mul(counts.panic_slots)?
    };
    let panic_word_allocs = counts
        .panic_slots
        .checked_add(2)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let panic_bytes = PreparedPanicPool::demand(PreparedPanicConfig {
        slots: counts.panic_slots,
        bytes_per_message: Bytes::new(counts.panic_message_bytes),
        overflow: panic_overflow,
    })?
    .region_payload
    .checked_add(word.checked_mul(panic_word_allocs)?)?
    .checked_add(panic_msg_overhead)?
    .get();

    // ONE shared `PreparedCleanupConfig` retained by both `PreparedScopePool` and `PreparedServer`.
    let cleanup_entries = counts
        .cleanup_entries_per_buffer
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let cleanup_vec_layout = Layout::array::<CleanupFailure<AsgiBridgeError>>(cleanup_entries)
        .map_err(|_| MemoryError::InvalidLayout)?;
    let cleanup_meta_allocs = 1usize
        .checked_add(usize::from(counts.cleanup_return_listeners > 0))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let cleanup_pool_bytes =
        PreparedCleanupPool::<AsgiBridgeError>::storage_bytes_with_return_listeners(
            counts.cleanup_buffers,
            counts.cleanup_entries_per_buffer,
            counts.cleanup_return_listeners,
        )?
        .checked_add(word.checked_mul(cleanup_meta_allocs)?)?
        .checked_add(
            sequential_allocation_overhead(cleanup_vec_layout)?
                .checked_mul(counts.cleanup_buffers)?,
        )?
        .get();
    let cleanup_frames_bytes = frame_pool_bytes(
        counts.cleanup_buffers,
        counts.cleanup_frame_layout,
        counts.cleanup_return_listeners,
    )?;
    let scope_demand = counts
        .scope_limits
        .pool_demand::<AsgiBridgeError>(counts.scopes_count)?;
    let scope_total_bytes = scope_demand
        .storage_payload
        .checked_add(word.checked_mul(scope_demand.allocation_requests)?)?
        .get();
    let align = combine_align(
        counts.cleanup_frame_layout.align(),
        cleanup_vec_layout.align(),
    );
    Ok((
        checked_sum([
            panic_bytes,
            cleanup_pool_bytes,
            cleanup_frames_bytes,
            scope_total_bytes,
        ])?,
        align,
    ))
}

/// Exact sequential partition payload bytes (excluding root `MemoryPlan` control header) and
/// required alignment for `REGION_HOST_META`.
fn host_meta_payload_demand(
    counts: &HostExecutionCounts,
    host_cap: PreparedHostCapacity,
    request_controls: PreparedRequestControlCapacity,
    observers: usize,
    word: Bytes,
) -> Result<(usize, usize), MemoryError> {
    let recipes_bytes = frame_pool_bytes(counts.recipe_slots, counts.recipe_frame_layout, 0)?;
    let work_bytes = frame_pool_bytes(counts.work_slots, counts.work_frame_layout, 0)?;
    let run_cleanup_bytes = frame_pool_bytes(
        counts.cleanup_frame_slots,
        counts.cleanup_run_frame_layout,
        0,
    )?;
    let callbacks_bytes =
        frame_pool_bytes(counts.callback_slots, counts.scope_callback_frame_layout, 0)?;
    let detached_cancel_bytes = RunFrames::cancellation_partition_bytes(
        counts.detached_cancel_slots,
        counts.cancel_listeners_per_slot,
    )?
    .get();
    let parent_groups =
        NonZeroUsize::new(counts.child_cancel_groups).ok_or(MemoryError::InvalidLayout)?;
    let links_per_parent =
        NonZeroUsize::new(counts.child_cancel_links_per_group).ok_or(MemoryError::InvalidLayout)?;
    let child_cancel_bytes = RunFrames::child_cancellation_groups_partition_bytes(
        counts.child_cancel_nodes,
        counts.cancel_listeners_per_slot,
        parent_groups,
        links_per_parent,
    )?
    .get();
    let host_lifecycle_cancel_bytes =
        PreparedCancellationBank::detached_partition_bytes(1, 1)?.get();
    let (scope_and_cleanup_bytes, scope_cleanup_align) =
        host_meta_scope_and_cleanup_demand(counts, word)?;
    let result_frames_bytes =
        frame_pool_bytes(counts.result_frames, counts.result_frame_layout, 0)?;
    let host_tables =
        PreparedServer::<AsgiBridgeError, AsgiBridgeEnv>::host_partition_demand_with_request_controls(
            host_cap,
            request_controls,
            observers,
        )?;
    let mem_owner_layout =
        RegionalOwner::<PreparedMemory<'static>, RegionAllocator<'static>>::layout();
    let regional_mem_owner_bytes = sequential_allocation_charge(mem_owner_layout)?.get();

    #[cfg(feature = "otel")]
    let otel_fallback_bytes = crate::extension_hooks::fallback_otel_storage_bytes()?.get();
    #[cfg(not(feature = "otel"))]
    let otel_fallback_bytes = 0usize;

    let mut align = core::mem::align_of::<usize>();
    for candidate in [
        counts.recipe_frame_layout.align(),
        counts.work_frame_layout.align(),
        counts.cleanup_run_frame_layout.align(),
        counts.scope_callback_frame_layout.align(),
        scope_cleanup_align,
        counts.result_frame_layout.align(),
        host_tables.alignment,
        mem_owner_layout.align(),
    ] {
        align = combine_align(align, candidate);
    }
    #[cfg(feature = "otel")]
    {
        align = combine_align(
            align,
            crate::extension_hooks::fallback_otel_control_alignment(),
        );
    }

    let bytes = checked_sum([
        recipes_bytes,
        work_bytes,
        run_cleanup_bytes,
        callbacks_bytes,
        detached_cancel_bytes,
        child_cancel_bytes,
        host_lifecycle_cancel_bytes,
        scope_and_cleanup_bytes,
        result_frames_bytes,
        host_tables.bytes.get(),
        regional_mem_owner_bytes,
        otel_fallback_bytes,
    ])?;
    Ok((bytes, align))
}

/// Build the 7 disjoint Rust segment partition descriptors for `MemoryPlan` layout measurement.
const fn segment_partitions(
    host_meta: usize,
    tokio: usize,
    requests: usize,
    bodies: usize,
    websocket: usize,
    bridge: usize,
) -> [Partition; 7] {
    [
        Partition {
            id: REGION_HOST_META,
            capacity: Bytes::new(host_meta),
        },
        Partition {
            id: REGION_TOKIO,
            capacity: Bytes::new(tokio),
        },
        Partition {
            id: REGION_REQUESTS,
            capacity: Bytes::new(requests),
        },
        Partition {
            id: REGION_BODIES,
            capacity: Bytes::new(bodies),
        },
        Partition {
            id: REGION_WEBSOCKET,
            capacity: Bytes::new(websocket),
        },
        Partition {
            id: REGION_BRIDGE,
            capacity: Bytes::new(bridge),
        },
        Partition {
            id: REGION_PROCESS,
            capacity: Bytes::new(0),
        },
    ]
}

/// Align raw partition payload floors and compute the exact root `MemoryPlan` control layout.
fn finalize_segment_demand(
    required_align: usize,
    host_meta_payload: usize,
    raw_partitions: [usize; 5],
) -> Result<AsgiRustDemand, MemoryError> {
    let [tokio_raw, req_raw, bodies_raw, ws_raw, bridge_raw] = raw_partitions;
    let min_tokio = align_up(tokio_raw, required_align).ok_or(MemoryError::ArithmeticOverflow)?;
    let min_requests = align_up(req_raw, required_align).ok_or(MemoryError::ArithmeticOverflow)?;
    let min_bodies = align_up(bodies_raw, required_align).ok_or(MemoryError::ArithmeticOverflow)?;
    let min_websocket = align_up(ws_raw, required_align).ok_or(MemoryError::ArithmeticOverflow)?;
    let min_bridge = align_up(bridge_raw, required_align).ok_or(MemoryError::ArithmeticOverflow)?;

    let probe_partitions = segment_partitions(0, 0, 0, 0, 0, 0);
    let control_layout = plan_control_layout_in_mojo(
        required_align,
        &probe_partitions,
        REGION_HOST_META,
        MemoryPolicy::BoundedAllocation,
    )?;
    let control_span =
        align_up(control_layout.size(), required_align).ok_or(MemoryError::ArithmeticOverflow)?;
    let base_meta = align_up(
        control_span
            .checked_add(host_meta_payload)
            .ok_or(MemoryError::ArithmeticOverflow)?,
        required_align,
    )
    .ok_or(MemoryError::ArithmeticOverflow)?;
    let prelim_total = checked_sum([
        base_meta,
        min_tokio,
        min_requests,
        min_bodies,
        min_websocket,
        min_bridge,
    ])?;
    let partitions = segment_partitions(
        base_meta,
        min_tokio,
        min_requests,
        min_bodies,
        min_websocket,
        min_bridge,
    );
    let layout = plan_layout_in_mojo(
        prelim_total,
        required_align,
        &partitions,
        REGION_HOST_META,
        MemoryPolicy::BoundedAllocation,
    )?;

    Ok(AsgiRustDemand {
        min_total_bytes: layout.size(),
        required_alignment: combine_align(layout.align(), required_align),
        min_host_meta_bytes: base_meta,
        min_tokio_bytes: min_tokio,
        min_requests_bytes: min_requests,
        min_bodies_bytes: min_bodies,
        min_websocket_bytes: min_websocket,
        min_bridge_bytes: min_bridge,
    })
}

/// Compute exact checked minimum physical bytes for every disjoint Rust partition.
///
/// # Errors
/// Returns `InvalidLayout` when required caller capacities are zero or invalid,
/// or `ArithmeticOverflow` if size calculation overflows.
pub fn compute_rust_demand(
    tokio_cfg: &AsgiTokioConfig,
    cap: &AsgiHostCapacities,
) -> Result<AsgiRustDemand, MemoryError> {
    validate_tokio_config(tokio_cfg)?;
    validate_host_capacities(cap)?;

    let word = word_allocation_overhead()?;
    let host_cap = prepared_host_capacity(cap)?;
    let counts = HostExecutionCounts::compute(tokio_cfg, cap, host_cap)?;
    let request_controls = prepared_request_control_capacity(host_cap)?;

    let reqs = usize::try_from(cap.max_concurrent_requests)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let frames_per_req = usize::try_from(cap.body_frames_per_request)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let chunk_bytes =
        usize::try_from(cap.max_body_chunk_bytes).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let native_bufs =
        usize::try_from(cap.native_byte_buffers).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let native_bytes_per = usize::try_from(cap.native_bytes_per_buffer)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let ws_conns = if cap.enable_websockets != 0 {
        usize::try_from(cap.max_ws_connections).map_err(|_| MemoryError::ArithmeticOverflow)?
    } else {
        0
    };
    let queued =
        usize::try_from(cap.max_queued_requests).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let observers =
        usize::try_from(cap.max_scope_extensions).map_err(|_| MemoryError::ArithmeticOverflow)?;

    let req_demand = requests_partition_demand(reqs, queued, word)?;
    let bodies_demand = bodies_partition_demand(
        reqs,
        frames_per_req,
        chunk_bytes,
        native_bufs,
        native_bytes_per,
    )?;
    let (tokio_bytes, tokio_align) = tokio_partition_demand(tokio_cfg, word)?;
    let (ws_bytes, ws_align) = websocket_partition_demand(ws_conns, word)?;
    let (bridge_bytes, bridge_align) = bridge_partition_demand(reqs, frames_per_req, ws_conns)?;
    let (host_meta_payload, host_meta_align) =
        host_meta_payload_demand(&counts, host_cap, request_controls, observers, word)?;

    let mut required_align = core::mem::align_of::<usize>();
    for candidate in [
        req_demand.alignment,
        bodies_demand.alignment,
        tokio_align,
        ws_align,
        bridge_align,
        host_meta_align,
    ] {
        required_align = combine_align(required_align, candidate);
    }

    finalize_segment_demand(
        required_align,
        host_meta_payload,
        [
            tokio_bytes,
            req_demand.bytes.get(),
            bodies_demand.bytes.get(),
            ws_bytes,
            bridge_bytes,
        ],
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::abi::ASGI_PROTO_HTTP1_AND_HTTP2;

    const fn valid_tokio_cfg() -> AsgiTokioConfig {
        AsgiTokioConfig {
            worker_threads: MIN_WORKER_THREADS,
            max_blocking_threads: 1,
            task_admission_limit: 8,
            blocking_admission_limit: 2,
            prepared_timers: 0,
            install_os_signal_cancel: 0,
            pad: [0; 3],
            diag_entries: 64,
            diag_messages: 64,
            diag_bytes_per_message: 256,
            diag_snapshots: 2,
        }
    }

    const fn valid_http1_cap() -> AsgiHostCapacities {
        AsgiHostCapacities {
            max_connections: 1,
            max_concurrent_requests: 1,
            max_queued_requests: 0,
            queue_wait_ms: 0,
            body_frames_per_request: 1,
            max_body_chunk_bytes: HTTP1_MIN_READ_BUFFER_BYTES,
            native_byte_buffers: 0,
            native_bytes_per_buffer: 0,
            max_response_header_fields: 8,
            max_response_header_bytes: 1024,
            max_ws_connections: 0,
            ws_max_message_bytes: 0,
            ws_read_buffer_bytes: 0,
            ws_write_buffer_bytes: 0,
            ws_max_write_buffer_bytes: 0,
            ws_max_frame_bytes: 0,
            max_scope_extensions: 0,
            drain_timeout_ms: 50,
            http1_header_timeout_ms: 0,
            idle_timeout_ms: 0,
            protocols: ASGI_PROTO_HTTP1,
            enable_websockets: 0,
            enable_lifespan: 0,
            pad: 0,
        }
    }

    #[test]
    fn rejects_invalid_tokio_config_without_clamping() -> Result<(), String> {
        type TokioMutator = fn(&mut AsgiTokioConfig);
        let base = valid_tokio_cfg();
        validate_tokio_config(&base).map_err(|e| format!("{e:?}"))?;

        let invalid_cases: [(&str, TokioMutator); 8] = [
            ("worker_threads < MIN_WORKER_THREADS", |c| {
                c.worker_threads = 1;
            }),
            ("max_blocking_threads=0", |c| c.max_blocking_threads = 0),
            ("task_admission_limit=0", |c| c.task_admission_limit = 0),
            ("blocking_admission_limit=0", |c| {
                c.blocking_admission_limit = 0;
            }),
            ("diag_entries=0", |c| c.diag_entries = 0),
            ("diag_messages=0", |c| c.diag_messages = 0),
            ("diag_bytes_per_message=0", |c| {
                c.diag_bytes_per_message = 0;
            }),
            ("diag_snapshots=0", |c| c.diag_snapshots = 0),
        ];

        for (label, mutate) in invalid_cases {
            let mut bad = base;
            mutate(&mut bad);
            if validate_tokio_config(&bad) != Err(MemoryError::InvalidLayout) {
                return Err(format!("expected InvalidLayout for {label}"));
            }
        }
        Ok(())
    }

    #[test]
    fn rejects_invalid_http_host_capacities_and_protocol_bounds() -> Result<(), String> {
        type CapMutator = fn(&mut AsgiHostCapacities);
        let base = valid_http1_cap();
        validate_host_capacities(&base).map_err(|e| format!("{e:?}"))?;

        let invalid_cases: [(&str, CapMutator); 15] = [
            ("max_connections=0", |c| c.max_connections = 0),
            ("max_concurrent_requests=0", |c| {
                c.max_concurrent_requests = 0;
            }),
            ("body_frames_per_request=0", |c| {
                c.body_frames_per_request = 0;
            }),
            ("max_body_chunk_bytes=0", |c| c.max_body_chunk_bytes = 0),
            ("max_response_header_fields=0", |c| {
                c.max_response_header_fields = 0;
            }),
            ("max_response_header_bytes=0", |c| {
                c.max_response_header_bytes = 0;
            }),
            ("drain_timeout_ms=0", |c| c.drain_timeout_ms = 0),
            ("protocols=0", |c| c.protocols = 0),
            ("protocols upper bits", |c| {
                c.protocols = ASGI_PROTO_HTTP1 | 0b100;
            }),
            ("queued with queue_wait_ms=0", |c| {
                c.max_queued_requests = 4;
                c.queue_wait_ms = 0;
            }),
            ("http1 chunk < 8192", |c| {
                c.protocols = ASGI_PROTO_HTTP1;
                c.max_body_chunk_bytes = HTTP1_MIN_READ_BUFFER_BYTES - 1;
            }),
            ("http2 chunk < 16384", |c| {
                c.protocols = ASGI_PROTO_HTTP2;
                c.max_body_chunk_bytes = HTTP2_MIN_FRAME_BYTES - 1;
            }),
            ("http2 chunk > 16777215", |c| {
                c.protocols = ASGI_PROTO_HTTP1_AND_HTTP2;
                c.max_body_chunk_bytes = HTTP2_MAX_FRAME_BYTES + 1;
            }),
            ("http2 stream window > HTTP2_MAX_WINDOW_BYTES", |c| {
                c.protocols = ASGI_PROTO_HTTP2;
                c.max_body_chunk_bytes = HTTP2_MAX_FRAME_BYTES;
                c.body_frames_per_request = 256;
            }),
            ("http2 connection window > HTTP2_MAX_WINDOW_BYTES", |c| {
                c.protocols = ASGI_PROTO_HTTP2;
                c.max_body_chunk_bytes = HTTP2_MAX_FRAME_BYTES;
                c.body_frames_per_request = 64;
                c.max_concurrent_requests = 4;
            }),
        ];

        for (label, mutate) in invalid_cases {
            let mut cfg = base;
            mutate(&mut cfg);
            if validate_host_capacities(&cfg) != Err(MemoryError::InvalidLayout) {
                return Err(format!("expected InvalidLayout for case: {label}"));
            }
        }
        Ok(())
    }

    #[test]
    fn rejects_invalid_websocket_host_capacities() -> Result<(), String> {
        type CapMutator = fn(&mut AsgiHostCapacities);
        let base = valid_http1_cap();
        let invalid_cases: [(&str, CapMutator); 5] = [
            ("ws read_buffer=0", |c| {
                c.enable_websockets = 1;
                c.max_ws_connections = 1;
                c.ws_write_buffer_bytes = 1024;
                c.ws_max_write_buffer_bytes = 2048;
                c.ws_max_frame_bytes = 1024;
                c.ws_max_message_bytes = 1024;
            }),
            ("ws write_buffer=0", |c| {
                c.enable_websockets = 1;
                c.max_ws_connections = 1;
                c.ws_read_buffer_bytes = 1024;
                c.ws_max_write_buffer_bytes = 2048;
                c.ws_max_frame_bytes = 1024;
                c.ws_max_message_bytes = 1024;
            }),
            ("ws max_write <= write", |c| {
                c.enable_websockets = 1;
                c.max_ws_connections = 1;
                c.ws_read_buffer_bytes = 1024;
                c.ws_write_buffer_bytes = 2048;
                c.ws_max_write_buffer_bytes = 2048;
                c.ws_max_frame_bytes = 1024;
                c.ws_max_message_bytes = 1024;
            }),
            ("ws max_frame=0", |c| {
                c.enable_websockets = 1;
                c.max_ws_connections = 1;
                c.ws_read_buffer_bytes = 1024;
                c.ws_write_buffer_bytes = 1024;
                c.ws_max_write_buffer_bytes = 2048;
                c.ws_max_message_bytes = 1024;
            }),
            ("ws max_message=0", |c| {
                c.enable_websockets = 1;
                c.max_ws_connections = 1;
                c.ws_read_buffer_bytes = 1024;
                c.ws_write_buffer_bytes = 1024;
                c.ws_max_write_buffer_bytes = 2048;
                c.ws_max_frame_bytes = 1024;
            }),
        ];

        for (label, mutate) in invalid_cases {
            let mut cfg = base;
            mutate(&mut cfg);
            if validate_host_capacities(&cfg) != Err(MemoryError::InvalidLayout) {
                return Err(format!("expected InvalidLayout for case: {label}"));
            }
        }
        Ok(())
    }

    #[test]
    fn zero_ws_connections_yields_exact_zero_websocket_floor() -> Result<(), String> {
        let tokio_cfg = valid_tokio_cfg();
        let cap = valid_http1_cap();
        let demand = compute_rust_demand(&tokio_cfg, &cap).map_err(|e| format!("{e:?}"))?;
        if demand.min_websocket_bytes != 0 {
            return Err(format!(
                "expected min_websocket_bytes == 0 when ws_conns == 0, got {}",
                demand.min_websocket_bytes
            ));
        }

        let mut ws_enabled_zero = cap;
        ws_enabled_zero.enable_websockets = 1;
        ws_enabled_zero.max_ws_connections = 0;
        let demand2 =
            compute_rust_demand(&tokio_cfg, &ws_enabled_zero).map_err(|e| format!("{e:?}"))?;
        if demand2.min_websocket_bytes != 0 {
            return Err(format!(
                "expected min_websocket_bytes == 0 when max_ws_connections == 0, got {}",
                demand2.min_websocket_bytes
            ));
        }

        // C-ABI `asgi_rust_demand` must return `AsgiStatus::Config` on invalid config.
        let mut bad_cap = cap;
        bad_cap.drain_timeout_ms = 0;
        let mut out = AsgiRustDemand::default();
        let code = unsafe {
            crate::asgi_rust_demand(&raw const tokio_cfg, &raw const bad_cap, &raw mut out)
        };
        if code != AsgiStatus::Config.as_i32() {
            return Err(format!(
                "expected AsgiStatus::Config ({}), got {code}",
                AsgiStatus::Config.as_i32()
            ));
        }
        Ok(())
    }

    struct DemandTestSegment {
        allocs: std::sync::atomic::AtomicUsize,
        deallocs: std::sync::atomic::AtomicUsize,
        dropped: std::sync::Arc<std::sync::atomic::AtomicBool>,
    }

    unsafe extern "C" fn test_seg_alloc(
        ctx: *mut std::ffi::c_void,
        size: usize,
        align: usize,
        out_err: *mut i32,
    ) -> *mut u8 {
        let seg = unsafe { &*ctx.cast::<DemandTestSegment>() };
        let Ok(layout) = Layout::from_size_align(size, align) else {
            if !out_err.is_null() {
                unsafe { out_err.write(AsgiStatus::Invalid.as_i32()) };
            }
            return core::ptr::null_mut();
        };
        seg.allocs.fetch_add(1, std::sync::atomic::Ordering::AcqRel);
        // SAFETY: `size > 0` ensured by `MojoRegionAllocator` and `layout` is valid.
        unsafe { std::alloc::alloc(layout) }
    }

    unsafe extern "C" fn test_seg_dealloc(
        ctx: *mut std::ffi::c_void,
        ptr: *mut u8,
        size: usize,
        align: usize,
    ) {
        let seg = unsafe { &*ctx.cast::<DemandTestSegment>() };
        if let Ok(layout) = Layout::from_size_align(size, align) {
            // SAFETY: `ptr` was allocated with `layout`.
            unsafe { std::alloc::dealloc(ptr, layout) };
        }
        seg.deallocs
            .fetch_add(1, std::sync::atomic::Ordering::AcqRel);
    }

    unsafe extern "C" fn test_seg_drop_ctx(ctx: *mut std::ffi::c_void) {
        if !ctx.is_null() {
            // SAFETY: sole owner transferred via `Box::into_raw`.
            let seg = unsafe { Box::from_raw(ctx.cast::<DemandTestSegment>()) };
            seg.dropped
                .store(true, std::sync::atomic::Ordering::Release);
        }
    }

    #[test]
    fn all_zero_diagnostics_computes_exact_floor_and_prepares_zero_diag_bytes() -> Result<(), String>
    {
        use crate::abi::{AsgiAllocatorVTable, AsgiRustSegmentBudget};
        use crate::server::HostExecutionStorage;
        use std::sync::Arc;
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

        let cap = valid_http1_cap();
        let full_cfg = valid_tokio_cfg();
        let full_demand = compute_rust_demand(&full_cfg, &cap).map_err(|e| format!("{e:?}"))?;

        let all_zero_cfg = AsgiTokioConfig {
            diag_entries: 0,
            diag_messages: 0,
            diag_bytes_per_message: 0,
            diag_snapshots: 0,
            ..full_cfg
        };
        validate_tokio_config(&all_zero_cfg).map_err(|e| format!("{e:?}"))?;
        if runtime_diagnostic_capacity(&all_zero_cfg)
            .map_err(|e| format!("{e:?}"))?
            .is_some()
        {
            return Err("expected None diagnostic capacity for 0,0,0,0".into());
        }
        let zero_demand = compute_rust_demand(&all_zero_cfg, &cap).map_err(|e| format!("{e:?}"))?;
        if zero_demand.min_tokio_bytes >= full_demand.min_tokio_bytes {
            return Err(format!(
                "expected min_tokio_bytes ({}) < full ({})",
                zero_demand.min_tokio_bytes, full_demand.min_tokio_bytes
            ));
        }
        if zero_demand.min_host_meta_bytes >= full_demand.min_host_meta_bytes {
            return Err(format!(
                "expected min_host_meta_bytes ({}) < full ({}) when panic text is 0",
                zero_demand.min_host_meta_bytes, full_demand.min_host_meta_bytes
            ));
        }

        // Disabled ring with non-zero `diag_bytes_per_message` keeps 0 diag bytes in `REGION_TOKIO`
        // while preserving panic text storage in `REGION_HOST_META`.
        let panic_only_cfg = AsgiTokioConfig {
            diag_entries: 0,
            diag_messages: 0,
            diag_bytes_per_message: full_cfg.diag_bytes_per_message,
            diag_snapshots: 0,
            ..full_cfg
        };
        let panic_only_demand =
            compute_rust_demand(&panic_only_cfg, &cap).map_err(|e| format!("{e:?}"))?;
        if panic_only_demand.min_tokio_bytes != zero_demand.min_tokio_bytes {
            return Err(format!(
                "expected identical min_tokio_bytes ({} vs {})",
                panic_only_demand.min_tokio_bytes, zero_demand.min_tokio_bytes
            ));
        }
        if panic_only_demand.min_host_meta_bytes != full_demand.min_host_meta_bytes {
            return Err(format!(
                "expected identical min_host_meta_bytes ({} vs {})",
                panic_only_demand.min_host_meta_bytes, full_demand.min_host_meta_bytes
            ));
        }

        // Exact-floor startup of `AsgiRustRuntime` + `HostExecutionStorage` succeeds with 0,0,0,0.
        let budget = AsgiRustSegmentBudget {
            total_segment_bytes: zero_demand.min_total_bytes,
            alignment: zero_demand.required_alignment,
            host_meta_bytes: zero_demand.min_host_meta_bytes,
            tokio_bytes: zero_demand.min_tokio_bytes,
            requests_bytes: zero_demand.min_requests_bytes,
            bodies_bytes: zero_demand.min_bodies_bytes,
            websocket_bytes: zero_demand.min_websocket_bytes,
            bridge_bytes: zero_demand.min_bridge_bytes,
            optional_process_bytes: 0,
        };
        let dropped = Arc::new(AtomicBool::new(false));
        let seg_ctx = Box::into_raw(Box::new(DemandTestSegment {
            allocs: AtomicUsize::new(0),
            deallocs: AtomicUsize::new(0),
            dropped: Arc::clone(&dropped),
        }))
        .cast::<std::ffi::c_void>();
        let vtable = AsgiAllocatorVTable {
            ctx: seg_ctx,
            allocate: test_seg_alloc,
            deallocate: test_seg_dealloc,
            drop_ctx: test_seg_drop_ctx,
        };
        {
            let rt = AsgiRustRuntime::create(vtable, budget, all_zero_cfg)
                .map_err(|st| format!("exact-floor AsgiRustRuntime::create failed: {st:?}"))?;
            if rt.diagnostics.is_some() {
                return Err("expected rt.diagnostics == None for 0,0,0,0".into());
            }
            let storage = HostExecutionStorage::prepare(&rt.memory, &all_zero_cfg, &cap)
                .map_err(|e| format!("exact-floor HostExecutionStorage::prepare failed: {e:?}"))?;
            if storage.diag_bytes_per_message() != 0 {
                return Err(format!(
                    "expected diag_bytes_per_message == 0, got {}",
                    storage.diag_bytes_per_message()
                ));
            }
            drop(storage);
            drop(rt);
        }
        if !dropped.load(Ordering::Acquire) {
            return Err("segment allocator ctx not released".into());
        }
        Ok(())
    }

    #[test]
    fn rejects_partial_zero_diagnostics_without_clamping() -> Result<(), String> {
        let base = valid_tokio_cfg();
        let cap = valid_http1_cap();
        let partial_cases: [(&str, u32, u32, u32, u32); 11] = [
            ("only entries non-zero", 1, 0, 0, 0),
            ("only messages non-zero", 0, 1, 0, 0),
            ("only snapshots non-zero", 0, 0, 0, 1),
            ("entries+messages only", 1, 1, 0, 0),
            ("entries+snapshots only", 1, 0, 0, 1),
            ("messages+snapshots only", 0, 1, 0, 1),
            ("entries+messages+bytes missing snapshots", 1, 1, 64, 0),
            ("entries+bytes+snapshots missing messages", 1, 0, 64, 1),
            ("messages+bytes+snapshots missing entries", 0, 1, 64, 1),
            ("ring non-zero with bytes=0", 1, 1, 0, 1),
            ("full ring with bytes=0", 64, 64, 0, 2),
        ];

        for (label, entries, messages, bytes, snapshots) in partial_cases {
            let cfg = AsgiTokioConfig {
                diag_entries: entries,
                diag_messages: messages,
                diag_bytes_per_message: bytes,
                diag_snapshots: snapshots,
                ..base
            };
            if validate_tokio_config(&cfg) != Err(MemoryError::InvalidLayout) {
                return Err(format!(
                    "expected InvalidLayout from validate_tokio_config for {label}"
                ));
            }
            if runtime_diagnostic_capacity(&cfg) != Err(MemoryError::InvalidLayout) {
                return Err(format!(
                    "expected InvalidLayout from runtime_diagnostic_capacity for {label}"
                ));
            }
            let mut out = AsgiRustDemand::default();
            let code =
                unsafe { crate::asgi_rust_demand(&raw const cfg, &raw const cap, &raw mut out) };
            if code != AsgiStatus::Config.as_i32() {
                return Err(format!(
                    "expected AsgiStatus::Config for {label}, got {code}"
                ));
            }
        }
        Ok(())
    }

    #[test]
    fn zero_native_buffers_charges_zero_and_rejects_half_zero() -> Result<(), String> {
        let tokio_cfg = valid_tokio_cfg();
        let zero_native_cap = valid_http1_cap();
        let zero_demand =
            compute_rust_demand(&tokio_cfg, &zero_native_cap).map_err(|e| format!("{e:?}"))?;

        let reqs = usize::try_from(zero_native_cap.max_concurrent_requests)
            .map_err(|_| String::from("reqs overflow"))?;
        let frames = usize::try_from(zero_native_cap.body_frames_per_request)
            .map_err(|_| String::from("frames overflow"))?;
        let chunk = usize::try_from(zero_native_cap.max_body_chunk_bytes)
            .map_err(|_| String::from("chunk overflow"))?;
        let body_policy = BodyPolicy {
            frames: NonZeroUsize::new(frames).ok_or_else(|| String::from("zero frames"))?,
            chunk_bytes: NonZeroUsize::new(chunk).ok_or_else(|| String::from("zero chunk"))?,
        };
        let channels_only = PreparedBodyChannelCapacity {
            channels: reqs,
            payloads_per_channel: frames,
            writers_per_channel: 2,
            blocking_sinks_per_channel: 0,
        }
        .partition_demand(body_policy)
        .map_err(|e| format!("{e:?}"))?;
        let bodies_zero =
            bodies_partition_demand(reqs, frames, chunk, 0, 0).map_err(|e| format!("{e:?}"))?;
        if bodies_zero.bytes != channels_only.bytes
            || bodies_zero.allocations != channels_only.allocations
        {
            return Err(format!(
                "expected 0,0 native buffers to equal channels-only demand ({bodies_zero:?} vs {channels_only:?})"
            ));
        }

        let mut non_zero_native = zero_native_cap;
        non_zero_native.native_byte_buffers = 4;
        non_zero_native.native_bytes_per_buffer = 4096;
        let with_native_demand =
            compute_rust_demand(&tokio_cfg, &non_zero_native).map_err(|e| format!("{e:?}"))?;
        if with_native_demand.min_bodies_bytes <= zero_demand.min_bodies_bytes {
            return Err(format!(
                "expected non-zero native buffers to increase min_bodies_bytes ({} <= {})",
                with_native_demand.min_bodies_bytes, zero_demand.min_bodies_bytes
            ));
        }

        let half_zero_cases = [
            (
                "native_byte_buffers > 0 with bytes_per_buffer == 0",
                4u32,
                0u32,
            ),
            (
                "native_byte_buffers == 0 with bytes_per_buffer > 0",
                0u32,
                4096u32,
            ),
        ];
        for (label, buffers, bytes_per) in half_zero_cases {
            let mut bad_cap = zero_native_cap;
            bad_cap.native_byte_buffers = buffers;
            bad_cap.native_bytes_per_buffer = bytes_per;
            if validate_host_capacities(&bad_cap) != Err(MemoryError::InvalidLayout) {
                return Err(format!("expected InvalidLayout for {label}"));
            }
            let mut out = AsgiRustDemand::default();
            let code = unsafe {
                crate::asgi_rust_demand(&raw const tokio_cfg, &raw const bad_cap, &raw mut out)
            };
            if code != AsgiStatus::Config.as_i32() {
                return Err(format!(
                    "expected AsgiStatus::Config for {label}, got {code}"
                ));
            }
        }
        Ok(())
    }
}
