//! Dedicated 6-partition Identity memory layout inside consumer's `Region[IdentitySegment]`
//! and volatile byte zeroing helper immune to LLVM `-O3` dead-store elimination.
//!
//! Zero `#[global_allocator]` lives here. Every partition is physically disjoint:
//! exhausting one partition (`identity.admission`, `identity.crypto`, `identity.invocations`,
//! `identity.security_records`, `identity.records`) returns a typed refusal strictly inside
//! that partition and never steals bytes from any sibling partition.

use crate::abi::{IdentityMemoryReport, IdentitySegmentBudget};
use effect::memory::{Bytes, MemoryError, MemoryPolicy, Partition, PreparedMemory, RegionId};
use mojo_effect_bridge::abi::MojoAllocatorVTable;
use mojo_effect_bridge::allocator::{prepare_partitioned_segment, to_abi_usage};
use zeroize::Zeroize;

/// Partition for `MemoryPlan` metadata, `RunFrames`, recipes, `GrantTable`, and bridge handles.
pub const REGION_ID_META: RegionId = RegionId::named("identity.meta");
/// Partition for `PreparedProviderAdmission` workflow concurrency control.
pub const REGION_ID_ADMISSION: RegionId = RegionId::named("identity.admission");
/// Partition for `PreparedIdentityCrypto` password-hashing worker quota and retained permits.
pub const REGION_ID_CRYPTO: RegionId = RegionId::named("identity.crypto");
/// Partition for `PreparedIdentityInvocations` diagnostic carrier slots.
pub const REGION_ID_INVOCATIONS: RegionId = RegionId::named("identity.invocations");
/// Partition for `PreparedSecurityRecords` per-invocation security DTO lanes.
pub const REGION_ID_SECURITY_RECORDS: RegionId = RegionId::named("identity.security_records");
/// Partition for `PreparedRecordMemory` / `RegionalRecordTable` private record byte buffers.
pub const REGION_ID_RECORDS: RegionId = RegionId::named("identity.records");

/// Build the 6 physically disjoint `Partition` descriptors from consumer's `IdentitySegmentBudget`.
#[must_use]
pub const fn build_identity_partitions(budget: &IdentitySegmentBudget) -> [Partition; 6] {
    [
        Partition {
            id: REGION_ID_META,
            capacity: Bytes::new(budget.meta_bytes),
        },
        Partition {
            id: REGION_ID_ADMISSION,
            capacity: Bytes::new(budget.admission_bytes),
        },
        Partition {
            id: REGION_ID_CRYPTO,
            capacity: Bytes::new(budget.crypto_bytes),
        },
        Partition {
            id: REGION_ID_INVOCATIONS,
            capacity: Bytes::new(budget.invocations_bytes),
        },
        Partition {
            id: REGION_ID_SECURITY_RECORDS,
            capacity: Bytes::new(budget.security_records_bytes),
        },
        Partition {
            id: REGION_ID_RECORDS,
            capacity: Bytes::new(budget.records_bytes),
        },
    ]
}

/// Prepare the partitioned `PreparedMemory<'static>` strictly inside consumer's `Region[IdentitySegment]`.
///
/// # Errors
/// Propagates `MemoryError` on invalid alignment, undersized total budget, or consumer refusal.
pub fn prepare_identity_segment(
    vtable: MojoAllocatorVTable,
    budget: &IdentitySegmentBudget,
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
    let partitions = build_identity_partitions(budget);
    prepare_partitioned_segment(
        vtable,
        budget.total_segment_bytes,
        budget.alignment,
        &partitions,
        REGION_ID_META,
        MemoryPolicy::BoundedAllocation,
    )
}

/// Snapshot per-partition active, peak, capacity, and refusal metrics across all 6 Identity partitions.
///
/// # Errors
/// Propagates `MemoryError` if a partition id cannot be queried.
pub fn snapshot_identity_memory(
    memory: &PreparedMemory<'static>,
) -> Result<IdentityMemoryReport, MemoryError> {
    let report = memory.report();
    Ok(IdentityMemoryReport {
        committed_bytes: report.committed.get(),
        root_control_bytes: report.control.get(),
        partition_storage_bytes: report.partition_storage.get(),
        meta: to_abi_usage(memory.usage(REGION_ID_META)?),
        admission: to_abi_usage(memory.usage(REGION_ID_ADMISSION)?),
        crypto: to_abi_usage(memory.usage(REGION_ID_CRYPTO)?),
        invocations: to_abi_usage(memory.usage(REGION_ID_INVOCATIONS)?),
        security_records: to_abi_usage(memory.usage(REGION_ID_SECURITY_RECORDS)?),
        records: to_abi_usage(memory.usage(REGION_ID_RECORDS)?),
    })
}

/// Zero a byte range via `zeroize::Zeroize` so LLVM `-O3` dead-store elimination cannot elide
/// secret scrubbing.
///
/// # Safety
/// `ptr` must be valid for exclusive writes of `len` contiguous bytes (or `len == 0`).
pub unsafe fn volatile_zero_bytes(ptr: *mut u8, len: usize) {
    if ptr.is_null() || len == 0 {
        return;
    }
    // SAFETY: caller guarantees `ptr..ptr+len` is valid for exclusive writes.
    let slice = unsafe { core::slice::from_raw_parts_mut(ptr, len) };
    slice.zeroize();
}
