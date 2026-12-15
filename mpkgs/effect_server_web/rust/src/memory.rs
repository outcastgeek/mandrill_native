//! Dedicated 2-partition Web memory layout inside consumer's `Region[WebSegment]`.
//!
//! Zero `#[global_allocator]` lives here. Both partitions (`web.host_ext` and
//! `web.prometheus_out`) are physically disjoint: exhausting one partition returns
//! a typed memory refusal strictly inside that partition and never steals bytes
//! from any sibling partition.

use crate::abi::{WebMemoryReport, WebSegmentBudget};
use effect::memory::{Bytes, MemoryError, MemoryPolicy, Partition, PreparedMemory, RegionId};
use mojo_effect_bridge::abi::MojoAllocatorVTable;
use mojo_effect_bridge::allocator::{prepare_partitioned_segment, to_abi_usage};

/// Regional partition backing Web runtime handles, extension fallbacks, diagnostics/SQL frames,
/// and Prometheus host execution tables.
pub const REGION_WEB_HOST_EXT: RegionId = RegionId::named("web.host_ext");
/// Regional partition backing Prometheus encoded metrics output buffers (`PreparedMetricsOutput`).
pub const REGION_WEB_PROMETHEUS_OUT: RegionId = RegionId::named("web.prometheus_out");

/// Build the 2 physically disjoint `Partition` descriptors from consumer's `WebSegmentBudget`.
#[must_use]
pub const fn build_web_partitions(budget: &WebSegmentBudget) -> [Partition; 2] {
    [
        Partition {
            id: REGION_WEB_HOST_EXT,
            capacity: Bytes::new(budget.host_ext_bytes),
        },
        Partition {
            id: REGION_WEB_PROMETHEUS_OUT,
            capacity: Bytes::new(budget.prometheus_out_bytes),
        },
    ]
}

/// Prepare the partitioned `PreparedMemory<'static>` strictly inside consumer's `Region[WebSegment]`.
///
/// # Errors
/// Propagates `MemoryError` on invalid alignment, undersized total budget, or consumer refusal.
pub fn prepare_web_segment(
    vtable: MojoAllocatorVTable,
    budget: &WebSegmentBudget,
) -> Result<PreparedMemory<'static>, MemoryError> {
    let sub_sum = budget
        .sub_partition_sum()
        .ok_or(MemoryError::ArithmeticOverflow)?;
    if sub_sum > budget.total_segment_bytes {
        return Err(MemoryError::BudgetExceeded {
            required: Bytes::new(sub_sum),
            available: Bytes::new(budget.total_segment_bytes),
        });
    }
    let partitions = build_web_partitions(budget);
    prepare_partitioned_segment(
        vtable,
        budget.total_segment_bytes,
        budget.alignment,
        &partitions,
        REGION_WEB_HOST_EXT,
        MemoryPolicy::BoundedAllocation,
    )
}

/// Snapshot per-partition active, peak, capacity, and refusal metrics across both Web partitions.
///
/// # Errors
/// Propagates `MemoryError` if a partition id cannot be queried.
pub fn snapshot_web_memory(
    memory: &PreparedMemory<'static>,
) -> Result<WebMemoryReport, MemoryError> {
    let report = memory.report();
    Ok(WebMemoryReport {
        committed_bytes: report.committed.get(),
        root_control_bytes: report.control.get(),
        partition_storage_bytes: report.partition_storage.get(),
        host_ext: to_abi_usage(memory.usage(REGION_WEB_HOST_EXT)?),
        prometheus_out: to_abi_usage(memory.usage(REGION_WEB_PROMETHEUS_OUT)?),
    })
}
