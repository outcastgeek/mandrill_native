//! Pure upfront checked lower-bound Identity memory demand calculator.
//!
//! Derives every partition floor, alignment, recipe frame count/layout, and `RunFrames`
//! (work, cleanup, detached cancellation) count/layout purely from Stage 4B
//! `crates/effect_server_identity` `PartitionDemand` / `IdentityOperationDemand` APIs,
//! Rust compile-time `Layout::new::<T>()`, `RegionalOwner::layout()`, and
//! `mojo_effect_bridge::allocator` exact layout calculators.
//!
//! ZERO `OnceLock` layout probes, ZERO `std::alloc::System` probe allocations, ZERO magic
//! numbers, ZERO silent floor clamps, and NEVER chooses a consumer's memory budget or
//! invents default capacities.

use crate::abi::{
    IdentityCapacities, IdentityDemand, IdentityEndpointBudget, IdentityEndpointConfig,
    IdentityEndpointDemand, IdentitySegmentBudget, IdentityStatus,
};
use crate::backend::RegionalRecordTable;
use crate::endpoints_bridge::{compute_endpoint_demand, validate_endpoint_budget};
use crate::grants::{GrantTable, SCOPE_HEADER_BYTES};
use crate::memory::{
    REGION_ID_ADMISSION, REGION_ID_CRYPTO, REGION_ID_INVOCATIONS, REGION_ID_META,
    REGION_ID_RECORDS, REGION_ID_SECURITY_RECORDS,
};
use crate::ops::{IdentityOpHandle, IdentityResultBuf, op_slot_owner_layout};
use crate::service::{
    IdentityBridgeHandle, backend_stack_owner_layout, bridge_operation_demand,
    definition_prepared_demand,
};
#[cfg(not(feature = "sqlx-turso"))]
use effect::memory::{Buffer, SlotPool};
use effect::memory::{Bytes, MemoryError, MemoryPolicy, Partition};
use effect_server_identity::components::PreparedIdentityCrypto;
#[cfg(feature = "sqlx-turso")]
use effect_server_identity::store::{
    invocation::PreparedIdentityInvocations, records::PreparedRecordMemory,
    schema::PreparedSecurityRecords,
};
use effect_server_identity::{
    IdentityOperationDemand, PartitionDemand, prepared_provider_admission_partition_demand,
};
use mojo_effect_bridge::allocator::{
    align_up, allocation_charge, allocation_overhead, plan_control_layout_in_mojo,
    plan_layout_in_mojo, regional_node_layout, word_allocation_overhead,
};
use std::alloc::Layout;
use std::num::NonZeroUsize;

/// Minimum cache-line alignment for consumer's `Region[IdentitySegment]`.
pub const IDENTITY_REQUIRED_ALIGN: usize = 64;
/// Listener slots per detached cancellation token in `RunFrames::with_cancellation`
/// and `PreparedProviderAdmission::prepare`.
pub const IDENTITY_CANCEL_LISTENERS: usize = 1;

/// Validated non-zero workload parameters unpacked from consumer's `IdentityCapacities`.
#[derive(Clone, Copy, Debug)]
struct ValidatedCapacities {
    workflow_admission: NonZeroUsize,
    password_managers: NonZeroUsize,
    invocations: NonZeroUsize,
    security_records_per_invocation: NonZeroUsize,
    security_record_bytes: NonZeroUsize,
    record_operations: NonZeroUsize,
    record_bytes: NonZeroUsize,
    scope_payload_bytes: NonZeroUsize,
    result_text_bytes: NonZeroUsize,
    grants_per_admitted_lane: NonZeroUsize,
}

/// Convert a nonzero `u32` capacity field into `NonZeroUsize` without clamping.
fn to_nz(v: u32) -> Result<NonZeroUsize, MemoryError> {
    let n = usize::try_from(v).map_err(|_| MemoryError::ArithmeticOverflow)?;
    NonZeroUsize::new(n).ok_or(MemoryError::InvalidLayout)
}

/// Validate and unpack every field of consumer's `IdentityCapacities`.
fn unpack_capacities(cap: &IdentityCapacities) -> Result<ValidatedCapacities, MemoryError> {
    let workflow_admission = to_nz(cap.workflow_admission)?;
    let pw = to_nz(cap.password_workers)?;
    let password_managers = to_nz(cap.password_managers)?;
    let invocations = to_nz(cap.invocations)?;
    let security_records_per_invocation = to_nz(cap.security_records_per_invocation)?;
    let security_record_bytes = to_nz(cap.security_record_bytes)?;
    let record_operations = to_nz(cap.record_operations)?;
    let record_bytes = to_nz(cap.record_bytes)?;
    let _ = to_nz(cap.challenge_capacity)?;
    let scope_payload_bytes = to_nz(cap.scope_payload_bytes)?;
    if scope_payload_bytes.get() < SCOPE_HEADER_BYTES {
        return Err(MemoryError::InvalidLayout);
    }
    let result_text_bytes = to_nz(cap.result_text_bytes)?;
    let grants_per_admitted_lane = to_nz(cap.grants_per_admitted_lane)?;
    if cap.max_blocking_threads > 0 {
        let blocking = to_nz(cap.max_blocking_threads)?;
        if pw > blocking {
            return Err(MemoryError::InvalidLayout);
        }
    }
    Ok(ValidatedCapacities {
        workflow_admission,
        password_managers,
        invocations,
        security_records_per_invocation,
        security_record_bytes,
        record_operations,
        record_bytes,
        scope_payload_bytes,
        result_text_bytes,
        grants_per_admitted_lane,
    })
}

/// Exact worst-case physical partition bytes consumed by `count` independent regional
/// allocations of `layout`.
fn charged_count_bytes(layout: Layout, count: usize) -> Result<Bytes, MemoryError> {
    allocation_charge(layout)?.checked_mul(count)
}

/// Exact per-buffer allocator overhead for `count` regional `Buffer`s of `bytes_each`.
fn buffer_pool_overhead(count: usize, bytes_each: usize) -> Result<Bytes, MemoryError> {
    let buf_layout = Layout::array::<u8>(bytes_each).map_err(|_| MemoryError::InvalidLayout)?;
    allocation_overhead(buf_layout)?.checked_mul(count)
}

/// Account for up to `IDENTITY_REQUIRED_ALIGN - 1` partition-start alignment loss if a consumer
/// assigns a non-64-byte-aligned byte allowance to an earlier partition, then align up.
fn align_sub_partition_bytes(payload: Bytes) -> Result<usize, MemoryError> {
    let padded = payload.checked_add(Bytes::new(IDENTITY_REQUIRED_ALIGN - 1))?;
    align_up(padded.get(), IDENTITY_REQUIRED_ALIGN).ok_or(MemoryError::ArithmeticOverflow)
}

/// Exact fresh-partition demand for a `SlotPool<T>` when `sqlx-turso` is disabled.
#[cfg(not(feature = "sqlx-turso"))]
fn slot_pool_demand<T>(count: usize) -> Result<PartitionDemand, MemoryError> {
    let size = SlotPool::<T>::storage_bytes(count)?.get();
    let t_align = core::mem::align_of::<T>();
    let word_align = core::mem::align_of::<usize>();
    let align = if t_align > word_align {
        t_align
    } else {
        word_align
    };
    let layout = Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)?;
    PartitionDemand::for_layout(layout)
}

/// Exact fresh-partition demand for `PreparedMemory::buffers` when `sqlx-turso` is disabled.
#[cfg(not(feature = "sqlx-turso"))]
fn buffer_pool_demand(count: usize, bytes: Bytes) -> Result<PartitionDemand, MemoryError> {
    let buf_layout = Layout::array::<u8>(bytes.get()).map_err(|_| MemoryError::InvalidLayout)?;
    slot_pool_demand::<Buffer<'static>>(count)?
        .checked_add(PartitionDemand::for_repeated_layout(buf_layout, count)?)
}

/// Compute the pure upfront `IdentityOperationDemand` for one admitted bridge workflow/stage run,
/// including root `run_cancellable_with_frames` overhead (`external_cancellation = true`).
fn root_operation_demand() -> Result<IdentityOperationDemand, MemoryError> {
    bridge_operation_demand()?.with_root_run(true)
}

/// Exact recipe `FramePool` frame layout required in `REGION_ID_META` for `IdentityDefinition::new_prepared`.
///
/// # Errors
/// Propagates `MemoryError` if the layout cannot be represented.
pub fn recipe_frame_layout() -> Result<Layout, MemoryError> {
    Ok(root_operation_demand()?.recipe.frame_layout)
}

/// Number of regional recipe frames provisioned in `REGION_ID_META` for `IdentityDefinition::new_prepared`.
///
/// Exact upfront recipe frame count per concurrent in-flight operation (`workflow_admission + invocations`).
///
/// # Errors
/// Propagates `MemoryError` on invalid capacity or overflow.
pub fn recipe_frame_count(cap: &IdentityCapacities) -> Result<usize, MemoryError> {
    op_handle_capacity(cap)?
        .checked_mul(root_operation_demand()?.recipe.frame_count)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Exact `RunFrames` work frame layout derived from `Effect::sync_execution_layout()`,
/// Stage 4B `IdentityOperationDemand`, and `Effect::stored_exit_future_with_context_layouts`.
///
/// # Errors
/// Propagates `MemoryError` if the layout cannot be represented.
pub fn run_work_frame_layout() -> Result<Layout, MemoryError> {
    Ok(root_operation_demand()?.work_layout)
}

/// Exact `RunFrames` cleanup frame layout derived from Stage 4B `IdentityOperationDemand`
/// and `Effect::sync_execution_layout()`.
///
/// # Errors
/// Propagates `MemoryError` if the layout cannot be represented.
pub fn run_cleanup_frame_layout() -> Result<Layout, MemoryError> {
    Ok(root_operation_demand()?.cleanup_layout)
}

/// Number of regional work frames provisioned in `REGION_ID_META` for `RunFrames`.
///
/// Pure linear product of `op_handle_capacity` and the exact combinator work-frame peak,
/// with zero arbitrary `+ N` cushions.
///
/// # Errors
/// Propagates `MemoryError` on invalid capacity or overflow.
pub fn run_work_frame_count(cap: &IdentityCapacities) -> Result<usize, MemoryError> {
    op_handle_capacity(cap)?
        .checked_mul(root_operation_demand()?.work_frames)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Number of independent regional cleanup frames provisioned in `REGION_ID_META` for `RunFrames`.
///
/// Pure linear product of `op_handle_capacity` and `IdentityOperationDemand::UNINTERRUPTIBLE_CLEANUP_FRAMES`,
/// with zero arbitrary `+ N` cushions.
///
/// # Errors
/// Propagates `MemoryError` on invalid capacity or overflow.
pub fn run_cleanup_frame_count(cap: &IdentityCapacities) -> Result<usize, MemoryError> {
    op_handle_capacity(cap)?
        .checked_mul(root_operation_demand()?.cleanup_frames)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Number of detached cancellation states provisioned in `REGION_ID_META` for `RunFrames`.
///
/// Pure linear product of `op_handle_capacity` and `IdentityOperationDemand::UNINTERRUPTIBLE_DETACHED_CANCELLATIONS`,
/// with zero arbitrary `+ N` cushions.
///
/// # Errors
/// Propagates `MemoryError` on invalid capacity or overflow.
pub fn run_cancellation_count(cap: &IdentityCapacities) -> Result<usize, MemoryError> {
    op_handle_capacity(cap)?
        .checked_mul(root_operation_demand()?.detached_cancellations)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Bounded regional `GrantTable` entry capacity derived strictly from consumer's workload capacities
/// (`(workflow_admission + invocations) * grants_per_admitted_lane`, zero silent floor clamp).
///
/// # Errors
/// Propagates `MemoryError` on invalid capacity or overflow.
pub fn grant_table_capacity(cap: &IdentityCapacities) -> Result<usize, MemoryError> {
    let per_lane = to_nz(cap.grants_per_admitted_lane)?.get();
    op_handle_capacity(cap)?
        .checked_mul(per_lane)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Bounded regional ASGI `EXT_IDENTITY_GRANT` scope projection slot count (`Buffer` + `ScopeGrantSlot`),
/// derived strictly as `workflow_admission + invocations` (zero silent floor clamp).
///
/// # Errors
/// Propagates `MemoryError` on invalid capacity or overflow.
pub fn scope_projection_slot_count(cap: &IdentityCapacities) -> Result<usize, MemoryError> {
    op_handle_capacity(cap)
}

/// Concurrent regional `IdentityOpHandle` / `IdentityResultBuf` capacity budgeted in `REGION_ID_META`,
/// derived strictly as `workflow_admission + invocations` (zero arbitrary cushion).
///
/// # Errors
/// Propagates `MemoryError` on invalid capacity or overflow.
pub fn op_handle_capacity(cap: &IdentityCapacities) -> Result<usize, MemoryError> {
    let wf = to_nz(cap.workflow_admission)?.get();
    let inv = to_nz(cap.invocations)?.get();
    wf.checked_add(inv).ok_or(MemoryError::ArithmeticOverflow)
}

/// Validate consumer's `IdentityCapacities`, including password worker alignment
/// (`password_workers <= max_blocking_threads` when `max_blocking_threads > 0`) and
/// `scope_payload_bytes >= SCOPE_HEADER_BYTES`.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if any required capacity is zero or violates invariants.
pub fn validate_capacities(cap: &IdentityCapacities) -> Result<(), MemoryError> {
    let _ = unpack_capacities(cap)?;
    Ok(())
}

/// Compute exact aligned byte floor for `REGION_ID_INVOCATIONS`.
fn invocations_partition_bytes(invocations: NonZeroUsize) -> Result<usize, MemoryError> {
    #[cfg(feature = "sqlx-turso")]
    let demand = PreparedIdentityInvocations::partition_demand(invocations.get())?;
    #[cfg(not(feature = "sqlx-turso"))]
    let demand = slot_pool_demand::<Option<u64>>(invocations.get())?;
    align_sub_partition_bytes(demand.bytes)
}

/// Compute exact aligned byte floor for `REGION_ID_SECURITY_RECORDS`.
fn security_records_partition_bytes(cap: ValidatedCapacities) -> Result<usize, MemoryError> {
    #[cfg(feature = "sqlx-turso")]
    let demand = PreparedSecurityRecords::partition_demand(
        cap.invocations,
        cap.security_records_per_invocation,
        Bytes::new(cap.security_record_bytes.get()),
    )?;
    #[cfg(not(feature = "sqlx-turso"))]
    let demand = {
        let total = cap
            .invocations
            .get()
            .checked_mul(cap.security_records_per_invocation.get())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        buffer_pool_demand(total, Bytes::new(cap.security_record_bytes.get()))?
    };
    align_sub_partition_bytes(demand.bytes)
}

/// Compute exact aligned byte floor for `REGION_ID_RECORDS` covering both `SQLx`
/// `PreparedRecordMemory` and memory-mode `RegionalRecordTable`.
fn records_partition_bytes(cap: ValidatedCapacities) -> Result<usize, MemoryError> {
    #[cfg(feature = "sqlx-turso")]
    let pool_demand =
        PreparedRecordMemory::partition_demand(cap.record_operations, cap.record_bytes)?;
    #[cfg(not(feature = "sqlx-turso"))]
    let pool_demand = buffer_pool_demand(
        cap.record_operations.get(),
        Bytes::new(cap.record_bytes.get()),
    )?;
    let owner_demand = PartitionDemand::for_layout(RegionalRecordTable::owner_layout())?;
    let index_demand = PartitionDemand::for_layout(RegionalRecordTable::index_array_layout(
        cap.record_operations.get(),
    )?)?;
    let total = pool_demand
        .checked_add(owner_demand)?
        .checked_add(index_demand)?;
    align_sub_partition_bytes(total.bytes)
}

/// Compute exact `MemoryPlan` control-table byte size inside `REGION_ID_META`.
fn root_control_partition_bytes() -> Result<Bytes, MemoryError> {
    let probe_partitions = [
        Partition {
            id: REGION_ID_META,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_ID_ADMISSION,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_ID_CRYPTO,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_ID_INVOCATIONS,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_ID_SECURITY_RECORDS,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_ID_RECORDS,
            capacity: Bytes::new(0),
        },
    ];
    let root_control_layout = plan_control_layout_in_mojo(
        IDENTITY_REQUIRED_ALIGN,
        &probe_partitions,
        REGION_ID_META,
        MemoryPolicy::BoundedAllocation,
    )?;
    align_up(root_control_layout.size(), IDENTITY_REQUIRED_ALIGN)
        .map(Bytes::new)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Compute exact `GrantTable` bytes inside `REGION_ID_META` for `op_cap` lanes.
fn grant_table_meta_bytes(
    cap: ValidatedCapacities,
    op_cap: usize,
    word: Bytes,
) -> Result<Bytes, MemoryError> {
    let grant_cap = op_cap
        .checked_mul(cap.grants_per_admitted_lane.get())
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let grant_owner_bytes = allocation_charge(GrantTable::entries_owner_layout())?;
    let grant_array_bytes = allocation_charge(GrantTable::entries_array_layout(grant_cap)?)?;
    let scope_payload_bytes =
        GrantTable::scope_payload_pool_bytes(op_cap, cap.scope_payload_bytes)?
            .checked_add(word)?
            .checked_add(buffer_pool_overhead(op_cap, cap.scope_payload_bytes.get())?)?;
    let scope_lease_bytes = GrantTable::scope_lease_pool_bytes(op_cap)?.checked_add(word)?;
    grant_owner_bytes
        .checked_add(grant_array_bytes)?
        .checked_add(scope_payload_bytes)?
        .checked_add(scope_lease_bytes)
}

/// Compute exact aligned byte floor for `REGION_ID_META`.
fn meta_partition_bytes(cap: ValidatedCapacities) -> Result<usize, MemoryError> {
    let word = word_allocation_overhead()?;
    let op_cap = cap
        .workflow_admission
        .get()
        .checked_add(cap.invocations.get())
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let root_control_bytes = root_control_partition_bytes()?;
    let def_demand = definition_prepared_demand()?;
    let op_demand = root_operation_demand()?;
    let op_storage = op_demand.total_partition_demand(op_cap, op_cap, IDENTITY_CANCEL_LISTENERS)?;
    let grant_bytes = grant_table_meta_bytes(cap, op_cap, word)?;
    let backend_owner_bytes = allocation_charge(backend_stack_owner_layout()?)?;
    let result_text_layout =
        Layout::array::<u8>(cap.result_text_bytes.get()).map_err(|_| MemoryError::InvalidLayout)?;
    let result_text_bytes = charged_count_bytes(result_text_layout, cap.workflow_admission.get())?;
    let bridge_handle_bytes = allocation_charge(regional_node_layout::<IdentityBridgeHandle>())?;
    let op_nodes_bytes = charged_count_bytes(regional_node_layout::<IdentityOpHandle>(), op_cap)?;
    let op_slots_bytes = charged_count_bytes(op_slot_owner_layout(), op_cap)?;
    let result_nodes_bytes =
        charged_count_bytes(regional_node_layout::<IdentityResultBuf>(), op_cap)?;

    let total = root_control_bytes
        .checked_add(def_demand.bytes)?
        .checked_add(op_storage.bytes)?
        .checked_add(grant_bytes)?
        .checked_add(backend_owner_bytes)?
        .checked_add(result_text_bytes)?
        .checked_add(bridge_handle_bytes)?
        .checked_add(op_nodes_bytes)?
        .checked_add(op_slots_bytes)?
        .checked_add(result_nodes_bytes)?;
    align_up(total.get(), IDENTITY_REQUIRED_ALIGN).ok_or(MemoryError::ArithmeticOverflow)
}

/// Compute exact checked minimum physical bytes for all 6 disjoint Identity partitions.
///
/// Delegates directly to Stage 4B upfront demand APIs:
/// - `prepared_provider_admission_partition_demand(0)`
/// - `PreparedIdentityCrypto::partition_demand(managers)`
/// - `PreparedIdentityInvocations::partition_demand(invocations)` (`sqlx-turso`)
/// - `PreparedSecurityRecords::partition_demand(invocations, records, bytes)` (`sqlx-turso`)
/// - `PreparedRecordMemory::partition_demand(ops, bytes)` (`sqlx-turso`)
/// - `IdentityDefinition::prepared_partition_demand()`
/// - `IdentityOperationDemand::total_partition_demand(...)`
/// - `mojo_effect_bridge::allocator::{allocation_charge, allocation_overhead,
///   word_allocation_overhead, plan_control_layout_in_mojo, plan_layout_in_mojo,
///   regional_node_layout, align_up}`
///
/// # Errors
/// Returns `InvalidLayout` if any required capacity is zero/invalid,
/// `scope_payload_bytes < SCOPE_HEADER_BYTES`, or `password_workers > max_blocking_threads`,
/// or `ArithmeticOverflow` on checked size overflow.
pub fn compute_identity_demand(cap: &IdentityCapacities) -> Result<IdentityDemand, MemoryError> {
    let valid = unpack_capacities(cap)?;

    let min_admission = align_sub_partition_bytes(
        prepared_provider_admission_partition_demand(IDENTITY_CANCEL_LISTENERS)?.bytes,
    )?;
    let min_crypto = align_sub_partition_bytes(
        PreparedIdentityCrypto::partition_demand(valid.password_managers)?.bytes,
    )?;
    let min_invocations = invocations_partition_bytes(valid.invocations)?;
    let min_security_records = security_records_partition_bytes(valid)?;
    let min_records = records_partition_bytes(valid)?;
    let min_meta = meta_partition_bytes(valid)?;

    let partitions = [
        Partition {
            id: REGION_ID_META,
            capacity: Bytes::new(min_meta),
        },
        Partition {
            id: REGION_ID_ADMISSION,
            capacity: Bytes::new(min_admission),
        },
        Partition {
            id: REGION_ID_CRYPTO,
            capacity: Bytes::new(min_crypto),
        },
        Partition {
            id: REGION_ID_INVOCATIONS,
            capacity: Bytes::new(min_invocations),
        },
        Partition {
            id: REGION_ID_SECURITY_RECORDS,
            capacity: Bytes::new(min_security_records),
        },
        Partition {
            id: REGION_ID_RECORDS,
            capacity: Bytes::new(min_records),
        },
    ];

    let sub_sum = min_meta
        .checked_add(min_admission)
        .and_then(|v| v.checked_add(min_crypto))
        .and_then(|v| v.checked_add(min_invocations))
        .and_then(|v| v.checked_add(min_security_records))
        .and_then(|v| v.checked_add(min_records))
        .ok_or(MemoryError::ArithmeticOverflow)?;

    let layout = plan_layout_in_mojo(
        sub_sum,
        IDENTITY_REQUIRED_ALIGN,
        &partitions,
        REGION_ID_META,
        MemoryPolicy::BoundedAllocation,
    )?;
    let required_align = if layout.align() > IDENTITY_REQUIRED_ALIGN {
        layout.align()
    } else {
        IDENTITY_REQUIRED_ALIGN
    };
    let raw_total = if layout.size() > sub_sum {
        layout.size()
    } else {
        sub_sum
    };
    let min_total = align_up(raw_total, required_align).ok_or(MemoryError::ArithmeticOverflow)?;

    Ok(IdentityDemand {
        required_alignment: required_align,
        min_total_segment_bytes: min_total,
        min_meta_bytes: min_meta,
        min_admission_bytes: min_admission,
        min_crypto_bytes: min_crypto,
        min_invocations_bytes: min_invocations,
        min_security_records_bytes: min_security_records,
        min_records_bytes: min_records,
    })
}

/// Validate that consumer's supplied `IdentitySegmentBudget` meets or exceeds every exact floor.
///
/// # Errors
/// Returns `MemoryError::BudgetExceeded` or `MemoryError::UnsupportedAlignment` / `InvalidLayout`.
pub fn validate_identity_budget(
    budget: &IdentitySegmentBudget,
    demand: &IdentityDemand,
) -> Result<(), MemoryError> {
    if !budget.alignment.is_power_of_two() || budget.alignment < demand.required_alignment {
        return Err(MemoryError::UnsupportedAlignment {
            requested: demand.required_alignment,
            supported: budget.alignment,
        });
    }
    let check_part = |have: usize, need: usize| -> Result<(), MemoryError> {
        if have < need {
            return Err(MemoryError::BudgetExceeded {
                required: Bytes::new(need),
                available: Bytes::new(have),
            });
        }
        Ok(())
    };
    check_part(budget.meta_bytes, demand.min_meta_bytes)?;
    check_part(budget.admission_bytes, demand.min_admission_bytes)?;
    check_part(budget.crypto_bytes, demand.min_crypto_bytes)?;
    check_part(budget.invocations_bytes, demand.min_invocations_bytes)?;
    check_part(
        budget.security_records_bytes,
        demand.min_security_records_bytes,
    )?;
    check_part(budget.records_bytes, demand.min_records_bytes)?;
    let sub_sum = budget
        .sub_partition_sum()
        .ok_or(MemoryError::ArithmeticOverflow)?;
    check_part(budget.total_segment_bytes, sub_sum)?;
    check_part(budget.total_segment_bytes, demand.min_total_segment_bytes)?;
    Ok(())
}

/// Compute exact checked D19 `IdentityEndpoints` demand.
///
/// Aggregates `PreparedWorkflowGroup::frame_demand`, `PreparedWorkflowGroup::frame_demand_with`,
/// `IdentityDefinition::authorization_stage_demand`, and `IdentityDefinition::cookie_stage_demand`.
///
/// # Errors
/// Returns `IdentityStatus` if config is invalid or layout arithmetic overflows.
pub fn compute_identity_endpoint_demand(
    cfg: &IdentityEndpointConfig,
) -> Result<IdentityEndpointDemand, IdentityStatus> {
    compute_endpoint_demand(cfg)
}

/// Validate consumer's supplied `IdentityEndpointBudget` against exact queried `IdentityEndpointDemand`.
///
/// # Errors
/// Returns `MemoryError::UnsupportedAlignment` or `MemoryError::BudgetExceeded`.
pub const fn validate_identity_endpoint_budget(
    budget: &IdentityEndpointBudget,
    demand: &IdentityEndpointDemand,
) -> Result<(), MemoryError> {
    validate_endpoint_budget(budget, demand)
}
