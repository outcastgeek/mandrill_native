//! Exact checked lower-bound Rust demand calculator delegating directly to
//! untouched `crates/effect_server::*::demand()` and `MemoryPlan::allocation_layout_in`.
//!
//! This calculator NEVER chooses a consumer's memory budget; it computes the minimum
//! physical floor required to validate the consumer's dedicated `AsgiRustSegmentBudget`.

use crate::abi::{AsgiHostCapacities, AsgiRustDemand, AsgiTokioConfig};
use crate::extension_hooks::{AsgiBridgeEnv, AsgiBridgeError};
use crate::memory_bridge::{
    MojoRegionAllocator, REGION_BODIES, REGION_BRIDGE, REGION_HOST_META, REGION_PROCESS,
    REGION_REQUESTS, REGION_TOKIO, REGION_WEBSOCKET,
};
use crate::server::prepared_host_capacity;
use effect::memory::{Bytes, MemoryError, MemoryPlan, Partition};
use effect_server::{
    BodyPolicy, PreparedBodyChannelCapacity, PreparedNativeBytesCapacity,
    PreparedRequestStorageCapacity, PreparedRequestStoragePool, PreparedResponseHeadersPool,
    PreparedServer,
};
use std::alloc::Layout;
use std::num::NonZeroUsize;

const REQUIRED_ALIGN: usize = 64;
const META_ALIGNMENT: usize = 4096;

#[must_use]
fn align_up(bytes: usize, align: usize) -> Option<usize> {
    let mask = align.checked_sub(1)?;
    bytes.checked_add(mask).map(|v| v & !mask)
}

/// Compute exact checked minimum physical bytes for every disjoint Rust partition.
///
/// # Errors
/// Returns `InvalidLayout` when required caller capacities are zero or invalid,
/// or `ArithmeticOverflow` if size calculation overflows.
#[allow(clippy::too_many_lines)]
pub fn compute_rust_demand(
    tokio_cfg: &AsgiTokioConfig,
    cap: &AsgiHostCapacities,
) -> Result<AsgiRustDemand, MemoryError> {
    if tokio_cfg.worker_threads < 2
        || tokio_cfg.task_admission_limit == 0
        || tokio_cfg.blocking_admission_limit == 0
        || cap.max_connections == 0
        || cap.max_concurrent_requests == 0
        || cap.protocols.trailing_zeros() >= 2
    {
        return Err(MemoryError::InvalidLayout);
    }

    let host_cap = prepared_host_capacity(cap);
    let conns = host_cap.connections;
    let reqs =
        usize::try_from(cap.max_concurrent_requests).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let request_slots = host_cap
        .connections
        .checked_mul(host_cap.requests_per_connection)
        .ok_or(MemoryError::ArithmeticOverflow)?
        .max(reqs);
    let frames_per_req = usize::try_from(cap.body_frames_per_request.max(1))
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let chunk_bytes = usize::try_from(cap.max_body_chunk_bytes.max(1))
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let native_bufs =
        usize::try_from(cap.native_byte_buffers).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let native_bytes_per =
        usize::try_from(cap.native_bytes_per_buffer).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let ws_conns = if cap.enable_websockets != 0 {
        usize::try_from(cap.max_ws_connections).map_err(|_| MemoryError::ArithmeticOverflow)?
    } else {
        0
    };
    let queued =
        usize::try_from(cap.max_queued_requests).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let timers =
        usize::try_from(tokio_cfg.prepared_timers).map_err(|_| MemoryError::ArithmeticOverflow)?;

    // 1. Requests partition floor via untouched effect_server demand APIs.
    let req_storage = PreparedRequestStoragePool::demand(PreparedRequestStorageCapacity {
        requests: request_slots,
        snapshots: request_slots.saturating_mul(4).max(4),
    })?;
    let resp_headers = PreparedResponseHeadersPool::demand(request_slots)?;
    let queue_bytes = queued.saturating_mul(256).saturating_add(4096);
    let min_requests = align_up(
        req_storage
            .region_bytes
            .get()
            .checked_add(resp_headers.region_bytes.get())
            .and_then(|v| v.checked_add(queue_bytes))
            .and_then(|v| v.checked_add(request_slots.saturating_mul(512)))
            .and_then(|v| v.checked_add(128 * 1024))
            .ok_or(MemoryError::ArithmeticOverflow)?,
        META_ALIGNMENT,
    )
    .ok_or(MemoryError::ArithmeticOverflow)?;

    // 2. Bodies partition floor via untouched effect_server body channel & native bytes demand.
    let body_policy = BodyPolicy {
        frames: NonZeroUsize::new(frames_per_req).ok_or(MemoryError::InvalidLayout)?,
        chunk_bytes: NonZeroUsize::new(chunk_bytes).ok_or(MemoryError::InvalidLayout)?,
    };
    let channel_demand = PreparedBodyChannelCapacity {
        channels: reqs,
        payloads_per_channel: frames_per_req,
        writers_per_channel: 2,
        blocking_sinks_per_channel: 0,
    }
    .demand(body_policy)?;
    let native_bytes_demand = PreparedNativeBytesCapacity {
        buffers: native_bufs,
        bytes_per_buffer: native_bytes_per,
    }
    .demand()?;
    let min_bodies = align_up(
        channel_demand
            .region_bytes
            .get()
            .checked_add(native_bytes_demand.region_bytes.get())
            .and_then(|v| v.checked_add(reqs.saturating_mul(frames_per_req).saturating_mul(256)))
            .and_then(|v| v.checked_add(64 * 1024))
            .ok_or(MemoryError::ArithmeticOverflow)?,
        META_ALIGNMENT,
    )
    .ok_or(MemoryError::ArithmeticOverflow)?;

    // 3. Tokio partition floor: RuntimeOwner::Regional frame + ProviderAdmission + timers.
    let rt_bytes = Layout::new::<tokio::runtime::Runtime>()
        .size()
        .saturating_add(4096);
    let timer_bytes = timers.saturating_mul(512);
    let min_tokio = align_up(
        rt_bytes
            .checked_add(timer_bytes)
            .and_then(|v| v.checked_add(128 * 1024))
            .ok_or(MemoryError::ArithmeticOverflow)?,
        META_ALIGNMENT,
    )
    .ok_or(MemoryError::ArithmeticOverflow)?;

    // 4. WebSocket partition floor.
    let min_websocket = align_up(
        ws_conns
            .saturating_mul(4096)
            .checked_add(16 * 1024)
            .ok_or(MemoryError::ArithmeticOverflow)?,
        META_ALIGNMENT,
    )
    .ok_or(MemoryError::ArithmeticOverflow)?;

    // 5. Bridge partition floor (ForeignBytes leases, host owned_run marker, invocation handles).
    let min_bridge = align_up(
        reqs.saturating_add(ws_conns)
            .saturating_add(4)
            .saturating_mul(4096)
            .checked_add(64 * 1024)
            .ok_or(MemoryError::ArithmeticOverflow)?,
        META_ALIGNMENT,
    )
    .ok_or(MemoryError::ArithmeticOverflow)?;

    // 6. Host metadata partition floor: PreparedServer tables + RunFrames + PreparedScopePool + recipes.
    let scopes_count = conns
        .saturating_add(reqs.saturating_mul(2))
        .saturating_add(16)
        .max(64);
    let recipe_slots = conns.saturating_add(reqs.saturating_mul(8)).max(128);
    let work_slots = conns
        .saturating_mul(16)
        .saturating_add(reqs.saturating_mul(32))
        .max(768);
    let cleanup_frame_slots = reqs.saturating_mul(800).max(8192);
    let callback_slots = scopes_count.saturating_mul(2).max(128);
    let run_frames_bytes = work_slots
        .saturating_mul(4096 + 256)
        .saturating_add(cleanup_frame_slots.saturating_mul(2048 + 256));
    let recipe_bytes = recipe_slots.saturating_mul(4096 + 256);
    let callback_bytes = callback_slots.saturating_mul(4096 + 256);
    let cleanup_bytes = scopes_count.saturating_mul(8).max(512).saturating_mul(2048);
    let panic_bytes = scopes_count.saturating_mul(2).max(128).saturating_mul(512);
    let cancel_bytes = scopes_count
        .saturating_mul(8)
        .max(512)
        .saturating_mul(4096);
    let scope_batch_bytes = scopes_count
        .saturating_mul(5)
        .saturating_mul(scopes_count.max(64))
        .saturating_mul(128);
    let native_slots_bytes =
        PreparedServer::<AsgiBridgeError, AsgiBridgeEnv>::native_slot_region_bytes(host_cap)?.get();
    let req_ctrl_bytes =
        PreparedServer::<AsgiBridgeError, AsgiBridgeEnv>::request_control_region_bytes(host_cap)?
            .get();
    let host_tables_bytes = native_slots_bytes
        .checked_add(req_ctrl_bytes)
        .and_then(|v| v.checked_add(host_cap.terminal_origins.saturating_mul(1024)))
        .and_then(|v| v.checked_add(conns.saturating_mul(1024)))
        .ok_or(MemoryError::ArithmeticOverflow)?;

    let base_meta = align_up(
        run_frames_bytes
            .checked_add(recipe_bytes)
            .and_then(|v| v.checked_add(callback_bytes))
            .and_then(|v| v.checked_add(cleanup_bytes))
            .and_then(|v| v.checked_add(panic_bytes))
            .and_then(|v| v.checked_add(cancel_bytes))
            .and_then(|v| v.checked_add(scope_batch_bytes))
            .and_then(|v| v.checked_add(host_tables_bytes))
            .and_then(|v| v.checked_add(2 * 1024 * 1024))
            .ok_or(MemoryError::ArithmeticOverflow)?,
        META_ALIGNMENT,
    )
    .ok_or(MemoryError::ArithmeticOverflow)?;

    let prelim_total = base_meta
        .checked_add(min_tokio)
        .and_then(|v| v.checked_add(min_requests))
        .and_then(|v| v.checked_add(min_bodies))
        .and_then(|v| v.checked_add(min_websocket))
        .and_then(|v| v.checked_add(min_bridge))
        .ok_or(MemoryError::ArithmeticOverflow)?;

    let partitions = [
        Partition {
            id: REGION_HOST_META,
            capacity: Bytes::new(base_meta),
        },
        Partition {
            id: REGION_TOKIO,
            capacity: Bytes::new(min_tokio),
        },
        Partition {
            id: REGION_REQUESTS,
            capacity: Bytes::new(min_requests),
        },
        Partition {
            id: REGION_BODIES,
            capacity: Bytes::new(min_bodies),
        },
        Partition {
            id: REGION_WEBSOCKET,
            capacity: Bytes::new(min_websocket),
        },
        Partition {
            id: REGION_BRIDGE,
            capacity: Bytes::new(min_bridge),
        },
        Partition {
            id: REGION_PROCESS,
            capacity: Bytes::new(0),
        },
    ];
    let plan = MemoryPlan::new(Bytes::new(prelim_total), &partitions)?
        .alignment(REQUIRED_ALIGN)?
        .metadata(REGION_HOST_META)?;
    let layout = plan.allocation_layout_in::<MojoRegionAllocator>()?;

    Ok(AsgiRustDemand {
        min_total_bytes: align_up(layout.size(), META_ALIGNMENT)
            .ok_or(MemoryError::ArithmeticOverflow)?,
        required_alignment: layout.align().max(REQUIRED_ALIGN),
        min_host_meta_bytes: base_meta,
        min_tokio_bytes: min_tokio,
        min_requests_bytes: min_requests,
        min_bodies_bytes: min_bodies,
        min_websocket_bytes: min_websocket,
        min_bridge_bytes: min_bridge,
    })
}
