//! Consumer-owned dedicated segment bridge (`MojoRegionAllocator` -> `MemoryPlan::prepare_in`).
//!
//! Zero `#[global_allocator]` and zero hardcoded default capacities live here. Every partition
//! inside the consumer's dedicated Rust segment (e.g., 128 MB carved from a 512 MB root) is
//! physically disjoint and strictly validated against `AsgiRustDemand`.

use crate::abi::{
    AsgiAllocatorVTable, AsgiRegionUsage, AsgiRustDemand, AsgiRustMemoryReport,
    AsgiRustSegmentBudget,
};
use effect::memory::{
    Bytes, MemoryError, MemoryPlan, MemoryPolicy, MemoryUsage, Partition, PreparedMemory, RegionId,
};
use std::alloc::{AllocError, Allocator, Layout};
use std::ptr::NonNull;

pub const REGION_HOST_META: RegionId = RegionId::named("asgi.host.meta");
pub const REGION_TOKIO: RegionId = RegionId::named("asgi.host.tokio");
pub const REGION_REQUESTS: RegionId = RegionId::named("asgi.host.requests");
pub const REGION_BODIES: RegionId = RegionId::named("asgi.host.bodies");
pub const REGION_WEBSOCKET: RegionId = RegionId::named("asgi.host.websocket");
pub const REGION_BRIDGE: RegionId = RegionId::named("asgi.bridge");
pub const REGION_PROCESS: RegionId = RegionId::named("asgi.host.process");

/// Rust `Allocator` backed by the consumer's dedicated Mojo `Region[RustServerSegment]`.
pub struct MojoRegionAllocator {
    vtable: AsgiAllocatorVTable,
}

impl MojoRegionAllocator {
    #[must_use]
    pub const fn new(vtable: AsgiAllocatorVTable) -> Self {
        Self { vtable }
    }
}

// SAFETY: Mojo's `RegionAllocator` / `PreparedMemory` synchronizes metadata under
// `BlockingSpinLock` and yields disjoint aligned byte spans across threads.
#[allow(clippy::non_send_fields_in_send_ty)]
unsafe impl Send for MojoRegionAllocator {}
unsafe impl Sync for MojoRegionAllocator {}

unsafe impl Allocator for MojoRegionAllocator {
    fn allocate(&self, layout: Layout) -> Result<NonNull<[u8]>, AllocError> {
        if layout.size() == 0 {
            let align = core::num::NonZeroUsize::new(layout.align()).ok_or(AllocError)?;
            return Ok(NonNull::slice_from_raw_parts(
                NonNull::without_provenance(align),
                0,
            ));
        }
        let mut err_code: i32 = 0;
        let raw = unsafe {
            (self.vtable.allocate)(
                self.vtable.ctx,
                layout.size(),
                layout.align(),
                &raw mut err_code,
            )
        };
        let ptr = NonNull::new(raw).ok_or(AllocError)?;
        Ok(NonNull::slice_from_raw_parts(ptr, layout.size()))
    }

    unsafe fn deallocate(&self, ptr: NonNull<u8>, layout: Layout) {
        if layout.size() == 0 {
            return;
        }
        unsafe {
            (self.vtable.deallocate)(self.vtable.ctx, ptr.as_ptr(), layout.size(), layout.align());
        }
    }
}

impl Drop for MojoRegionAllocator {
    fn drop(&mut self) {
        unsafe { (self.vtable.drop_ctx)(self.vtable.ctx) };
    }
}

/// Validate that the consumer's dedicated Rust segment and every disjoint sub-partition
/// meet or exceed the checked demand floor.
///
/// # Errors
/// Returns `InvalidLayout` for invalid alignment/overflow or `BudgetExceeded` if any
/// consumer-assigned partition is smaller than its physical floor or their sum exceeds the segment.
pub fn validate_rust_segment_budget(
    budget: &AsgiRustSegmentBudget,
    floor: &AsgiRustDemand,
) -> Result<(), MemoryError> {
    if !budget.alignment.is_power_of_two() || budget.alignment < floor.required_alignment {
        return Err(MemoryError::InvalidLayout);
    }
    if budget.total_segment_bytes < floor.min_total_bytes
        || budget.host_meta_bytes < floor.min_host_meta_bytes
        || budget.tokio_bytes < floor.min_tokio_bytes
        || budget.requests_bytes < floor.min_requests_bytes
        || budget.bodies_bytes < floor.min_bodies_bytes
        || budget.websocket_bytes < floor.min_websocket_bytes
        || budget.bridge_bytes < floor.min_bridge_bytes
    {
        return Err(MemoryError::BudgetExceeded {
            required: Bytes::new(floor.min_total_bytes),
            available: Bytes::new(budget.total_segment_bytes),
        });
    }
    let sum = budget
        .host_meta_bytes
        .checked_add(budget.tokio_bytes)
        .and_then(|v| v.checked_add(budget.requests_bytes))
        .and_then(|v| v.checked_add(budget.bodies_bytes))
        .and_then(|v| v.checked_add(budget.websocket_bytes))
        .and_then(|v| v.checked_add(budget.bridge_bytes))
        .and_then(|v| v.checked_add(budget.optional_process_bytes))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    if sum > budget.total_segment_bytes {
        return Err(MemoryError::BudgetExceeded {
            required: Bytes::new(sum),
            available: Bytes::new(budget.total_segment_bytes),
        });
    }
    Ok(())
}

/// Build the 7 disjoint `Partition` descriptors from the consumer's `AsgiRustSegmentBudget`.
#[must_use]
pub const fn segment_partitions(budget: &AsgiRustSegmentBudget) -> [Partition; 7] {
    [
        Partition {
            id: REGION_HOST_META,
            capacity: Bytes::new(budget.host_meta_bytes),
        },
        Partition {
            id: REGION_TOKIO,
            capacity: Bytes::new(budget.tokio_bytes),
        },
        Partition {
            id: REGION_REQUESTS,
            capacity: Bytes::new(budget.requests_bytes),
        },
        Partition {
            id: REGION_BODIES,
            capacity: Bytes::new(budget.bodies_bytes),
        },
        Partition {
            id: REGION_WEBSOCKET,
            capacity: Bytes::new(budget.websocket_bytes),
        },
        Partition {
            id: REGION_BRIDGE,
            capacity: Bytes::new(budget.bridge_bytes),
        },
        Partition {
            id: REGION_PROCESS,
            capacity: Bytes::new(budget.optional_process_bytes),
        },
    ]
}

/// Prepare Rust's `PreparedMemory<'static>` directly inside the consumer's dedicated Mojo
/// `Region[RustServerSegment]` with physically disjoint partitions.
///
/// # Errors
/// Propagates layout, budget, or consumer-allocator refusal errors.
pub fn prepare_rust_segment(
    vtable: AsgiAllocatorVTable,
    budget: &AsgiRustSegmentBudget,
) -> Result<PreparedMemory<'static>, MemoryError> {
    if !budget.alignment.is_power_of_two() || budget.total_segment_bytes == 0 {
        return Err(MemoryError::InvalidLayout);
    }
    let partitions = segment_partitions(budget);
    // BoundedAllocation permits dynamic frame/slot recycling strictly within each disjoint
    // partition's hard cap — never across partitions and never falling back to global heap.
    let policy = MemoryPolicy::BoundedAllocation;
    MemoryPlan::new(Bytes::new(budget.total_segment_bytes), &partitions)?
        .policy(policy)
        .alignment(budget.alignment)?
        .metadata(REGION_HOST_META)?
        .prepare_in(MojoRegionAllocator::new(vtable))
}

#[must_use]
const fn to_abi_usage(usage: MemoryUsage) -> AsgiRegionUsage {
    AsgiRegionUsage {
        capacity_bytes: usage.reserved.get(),
        active_bytes: usage.active_backing.get(),
        peak_bytes: usage.high_water_backing.get(),
        refusals: usage.rejected_allocations,
    }
}

/// Snapshot unified per-partition memory usage without double-counting the parent Mojo slab.
///
/// # Errors
/// Returns `UnknownRegion` if any expected partition is missing.
pub fn snapshot_rust_memory(
    memory: &PreparedMemory<'static>,
) -> Result<AsgiRustMemoryReport, MemoryError> {
    let report = memory.report();
    Ok(AsgiRustMemoryReport {
        committed_bytes: report.committed.get(),
        root_control_bytes: report.control.get(),
        partition_storage_bytes: report.partition_storage.get(),
        host_meta: to_abi_usage(memory.usage(REGION_HOST_META)?),
        tokio: to_abi_usage(memory.usage(REGION_TOKIO)?),
        requests: to_abi_usage(memory.usage(REGION_REQUESTS)?),
        bodies: to_abi_usage(memory.usage(REGION_BODIES)?),
        websocket: to_abi_usage(memory.usage(REGION_WEBSOCKET)?),
        bridge: to_abi_usage(memory.usage(REGION_BRIDGE)?),
        process: to_abi_usage(memory.usage(REGION_PROCESS)?),
    })
}
