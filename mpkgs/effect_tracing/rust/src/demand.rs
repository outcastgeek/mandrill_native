//! Exact checked lower-bound memory demand calculator for `mpkgs/effect_tracing`.
//!
//! Delegates directly to `crates/effect` and `crates/effect_tracing` exact storage and demand APIs:
//! - `effect_tracing::PreparedTracingCapacity::partition_demand()`
//! - `effect_tracing::TracingStorage::control_frame_layout()`
//! - `effect_tracing::TracingBackend::logger_prepared_control_frame_layout()`
//! - `effect::PreparedDiagnosticCapacity::storage_bytes()`
//! - `effect::PreparedTraceCapacity::storage_bytes()`
//! - `effect::memory::FramePool::storage_bytes()`
//! - `mojo_effect_bridge::allocator::{align_up, allocation_charge, allocation_overhead,
//!   plan_control_layout_in_mojo, plan_layout_in_mojo, regional_node_layout,
//!   word_allocation_overhead}`
//!
//! ZERO magic byte multipliers, ZERO private layout mirrors, and NEVER selects or hardcodes
//! consumer capacities or span levels.

use crate::abi::{CTracingCapacity, CTracingDemand, CTracingSegmentBudget, decode_span_level};
use crate::spans::{MAX_ANNOTATION_PAIRS, nonzero_spans};
use crate::{TracingBridgeHandle, copy_prepared_annotations};
use core::alloc::Layout;
use core::mem::{align_of, size_of};
use core::num::NonZeroUsize;
use effect::memory::{
    Buffer, Bytes, FramePool, MemoryError, MemoryPolicy, Partition, RegionId, SlotPool,
};
use effect::{PreparedDiagnosticCapacity, PreparedTraceCapacity};
use effect_tracing::{PreparedTracingCapacity, TracingBackend, TracingStorage};
use mojo_effect_bridge::abi::BridgeStatus;
use mojo_effect_bridge::allocator::{
    align_up, allocation_charge, allocation_overhead, plan_control_layout_in_mojo,
    plan_layout_in_mojo, regional_node_layout, word_allocation_overhead,
};

/// Disjoint partition hosting `MemoryPlan` metadata, `FramePool`, `PreparedDiagnostics`,
/// and the regional `TracingBridgeHandle` node.
pub const REGION_CONTROLS: RegionId = RegionId::named("tracing.controls");
/// Disjoint partition hosting `TracingBackend` prepared spans and `PreparedTracePool` buffers.
pub const REGION_SPANS: RegionId = RegionId::named("tracing.spans");

/// Minimum hardware cache-line payload alignment guaranteed for tracing segments.
pub const REQUIRED_ALIGN: usize = 64;
/// Minimum control frames required by `TracingBridgeHandle`:
/// `1` for `TracingBackend::prepare` (`TracingStorage`) + `1` for `TracingBackend::logger_prepared`.
pub const MIN_CONTROL_FRAMES: usize = 2;
/// Snapshots borrowed concurrently per `Logger::emit_prepared` call (input + redacted output).
const TRACE_SNAPSHOTS_PER_CONTROL_FRAME: usize = 2;
/// Native-word length prefixes per packed annotation pair (`[key_len][key][val_len][val]`).
const PACKED_PAIR_HEADER_WORDS: usize = 2;
/// Maximum decimal UTF-8 bytes of a `u64` span identifier (`18446744073709551615`).
const MAX_SPAN_ID_TEXT_BYTES: usize = 20;
/// Fixed word-aligned slabs allocated by `PreparedDiagnostics::prepare`:
/// `SlotPool<Core>` + `PreparedWaiting` + `SlotPool<Text>` + `PreparedChunkPool` slot table.
const DIAGNOSTIC_FIXED_SLABS: usize = 4;

/// Validated non-zero tracing capacity bundle derived strictly from consumer `CTracingCapacity`.
#[derive(Clone, Copy, Debug)]
pub struct ValidatedTracingCapacity {
    /// Validated span and metadata bounds passed to `TracingBackend::prepare`.
    pub prepared: PreparedTracingCapacity,
    /// Validated prepared diagnostic queue, message, and drain-snapshot bounds.
    pub diagnostics: PreparedDiagnosticCapacity,
    /// Validated prepared trace snapshot pool bounds for `TracingBackend::logger_prepared`.
    pub trace_pool: PreparedTraceCapacity,
    /// Validated explicit native `tracing::Level` for created spans.
    pub span_level: tracing::Level,
}

/// Combine two layouts into the tightest `Layout` that fits either payload.
fn union_layout(first: Layout, second: Layout) -> Result<Layout, MemoryError> {
    let align = first.align().max(second.align());
    let size =
        align_up(first.size().max(second.size()), align).ok_or(MemoryError::ArithmeticOverflow)?;
    Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)
}

/// Exact control frame layout provisioned inside `tracing.controls`, derived directly from:
/// - `TracingStorage::control_frame_layout()` for `TracingBackend::prepare`
/// - `TracingBackend::logger_prepared_control_frame_layout()` for `TracingBackend::logger_prepared`
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow` if the combined
/// layout cannot be formed.
pub fn control_frame_layout() -> Result<Layout, MemoryError> {
    let storage_layout = TracingStorage::control_frame_layout();
    let logger_layout =
        TracingBackend::logger_prepared_control_frame_layout(&copy_prepared_annotations);
    union_layout(storage_layout, logger_layout)
}

/// Build validated `PreparedDiagnosticCapacity` strictly from consumer fields on `CTracingCapacity`.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow` if any diagnostic
/// dimension is zero or overflows.
pub fn prepared_diagnostic_capacity(
    cap: &CTracingCapacity,
) -> Result<PreparedDiagnosticCapacity, MemoryError> {
    let entries = NonZeroUsize::new(cap.diagnostic_entries).ok_or(MemoryError::InvalidLayout)?;
    let snapshots =
        NonZeroUsize::new(cap.diagnostic_snapshots).ok_or(MemoryError::InvalidLayout)?;
    if cap.diagnostic_message_bytes == 0 {
        return Err(MemoryError::InvalidLayout);
    }
    let snapshot_factor = 1usize
        .checked_add(snapshots.get())
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let messages_count = entries
        .get()
        .checked_mul(snapshot_factor)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let messages = NonZeroUsize::new(messages_count).ok_or(MemoryError::InvalidLayout)?;
    let diag_cap = PreparedDiagnosticCapacity {
        entries,
        messages,
        bytes_per_message: Bytes::new(cap.diagnostic_message_bytes),
        snapshots,
    };
    let _ = diag_cap.storage_bytes()?;
    Ok(diag_cap)
}

/// Build `PreparedTraceCapacity` for `TracingBackend::logger_prepared` inside `REGION_SPANS`.
///
/// Each concurrent log emission borrows `2` snapshots (input + redacted output), so provisioning
/// `2 * controls_frames` snapshots guarantees at least `4` concurrent slots (`controls_frames >= 2`).
///
/// # Errors
/// Returns `MemoryError::ArithmeticOverflow` or `MemoryError::InvalidLayout` if counts or byte
/// budgets overflow.
pub fn trace_pool_capacity(cap: &CTracingCapacity) -> Result<PreparedTraceCapacity, MemoryError> {
    let snapshots = cap
        .controls_frames
        .checked_mul(TRACE_SNAPSHOTS_PER_CONTROL_FRAME)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let bytes_per_snapshot =
        Bytes::new(MAX_SPAN_ID_TEXT_BYTES).checked_add(Bytes::new(cap.annotation_bytes))?;
    let trace_cap = PreparedTraceCapacity {
        snapshots,
        annotations: cap.annotations,
        bytes_per_snapshot,
    };
    let _ = trace_cap.storage_bytes()?;
    Ok(trace_cap)
}

/// Validate caller-supplied `CTracingCapacity` and resolve all typed capacities and `span_level`.
///
/// # Errors
/// Returns:
/// - `BridgeStatus::Config` if `span_level` is not a valid `TRACING_SPAN_LEVEL_*` (`1..=5`)
/// - `BridgeStatus::Invalid` if any capacity is zero, below minimum, or exceeds `MAX_ANNOTATION_PAIRS`
pub fn validate_capacity(cap: &CTracingCapacity) -> Result<ValidatedTracingCapacity, BridgeStatus> {
    let span_level = decode_span_level(cap.span_level).ok_or(BridgeStatus::Config)?;
    let spans = nonzero_spans(cap.spans).map_err(BridgeStatus::from_memory)?;
    if cap.name_bytes == 0
        || cap.controls_frames < MIN_CONTROL_FRAMES
        || cap.annotations > MAX_ANNOTATION_PAIRS
    {
        return Err(BridgeStatus::Invalid);
    }
    let min_pair = PACKED_PAIR_HEADER_WORDS
        .checked_mul(size_of::<usize>())
        .ok_or(BridgeStatus::Invalid)?;
    if cap.annotations > 0 && cap.annotation_bytes < min_pair {
        return Err(BridgeStatus::Invalid);
    }
    let prepared = PreparedTracingCapacity {
        spans,
        name_bytes: Bytes::new(cap.name_bytes),
        annotations: cap.annotations,
        annotation_bytes: Bytes::new(cap.annotation_bytes),
    };
    let _ = prepared
        .partition_demand()
        .map_err(BridgeStatus::from_memory)?;
    let diagnostics = prepared_diagnostic_capacity(cap).map_err(BridgeStatus::from_memory)?;
    let trace_pool = trace_pool_capacity(cap).map_err(BridgeStatus::from_memory)?;
    Ok(ValidatedTracingCapacity {
        prepared,
        diagnostics,
        trace_pool,
        span_level,
    })
}

/// Compute exact regional charge for a `FramePool` of `count` frames with `frame_layout`.
fn frame_pool_region_bytes(count: usize, frame_layout: Layout) -> Result<Bytes, MemoryError> {
    let total_payload = FramePool::storage_bytes(count, frame_layout)?.get();
    let frames_payload = frame_layout
        .size()
        .checked_mul(count)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let cells_size = total_payload
        .checked_sub(frames_payload)
        .ok_or(MemoryError::InvalidLayout)?;
    let cells_layout = Layout::from_size_align(cells_size, align_of::<usize>())
        .map_err(|_| MemoryError::InvalidLayout)?;
    allocation_charge(cells_layout)?
        .checked_add(allocation_charge(frame_layout)?.checked_mul(count)?)
}

/// Compute exact regional charge for `PreparedDiagnostics::prepare`.
fn diagnostics_region_bytes(
    diag_cap: PreparedDiagnosticCapacity,
    word_overhead: Bytes,
) -> Result<Bytes, MemoryError> {
    let payload = diag_cap.storage_bytes()?;
    let msg_layout = Layout::array::<u8>(diag_cap.bytes_per_message.get())
        .map_err(|_| MemoryError::InvalidLayout)?;
    let msg_overhead = allocation_overhead(msg_layout)?.checked_mul(diag_cap.messages.get())?;
    let word_slabs = DIAGNOSTIC_FIXED_SLABS
        .checked_add(diag_cap.snapshots.get())
        .ok_or(MemoryError::ArithmeticOverflow)?;
    payload
        .checked_add(word_overhead.checked_mul(word_slabs)?)?
        .checked_add(msg_overhead)
}

/// Compute minimum aligned bytes for `REGION_SPANS` (`TracingBackend::prepare` + `PreparedTracePool`).
fn min_spans_partition_bytes(valid: &ValidatedTracingCapacity) -> Result<usize, MemoryError> {
    let spans_demand = valid.prepared.partition_demand()?;
    let trace_cap = valid.trace_pool;
    let trace_slot_bytes = SlotPool::<Buffer<'static>>::storage_bytes(trace_cap.snapshots)?.get();
    let trace_slot_layout = Layout::from_size_align(
        trace_slot_bytes,
        align_of::<Buffer<'static>>().max(align_of::<usize>()),
    )
    .map_err(|_| MemoryError::InvalidLayout)?;
    let trace_buf_bytes = trace_cap
        .bytes_per_snapshot
        .checked_add(Bytes::new(size_of::<usize>()))?
        .get();
    let trace_buf_layout =
        Layout::array::<u8>(trace_buf_bytes).map_err(|_| MemoryError::InvalidLayout)?;
    let trace_pool_bytes = allocation_charge(trace_slot_layout)?
        .checked_add(allocation_charge(trace_buf_layout)?.checked_mul(trace_cap.snapshots)?)?;

    // Account for up to `REQUIRED_ALIGN - 1` partition-start alignment rounding if a consumer
    // assigns a non-64-byte-aligned `controls_bytes` ahead of `tracing.spans`.
    let spans_raw = spans_demand
        .partition_bytes
        .checked_add(trace_pool_bytes)?
        .checked_add(Bytes::new(REQUIRED_ALIGN - 1))?;
    align_up(spans_raw.get(), REQUIRED_ALIGN).ok_or(MemoryError::ArithmeticOverflow)
}

/// Compute minimum aligned bytes for `REGION_CONTROLS` (metadata, `FramePool`, diagnostics,
/// and regional `TracingBridgeHandle` node).
fn min_controls_partition_bytes(
    cap: &CTracingCapacity,
    valid: &ValidatedTracingCapacity,
    word_overhead: Bytes,
) -> Result<usize, MemoryError> {
    let probe_partitions = [
        Partition {
            id: REGION_CONTROLS,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_SPANS,
            capacity: Bytes::new(0),
        },
    ];
    let root_control_layout = plan_control_layout_in_mojo(
        REQUIRED_ALIGN,
        &probe_partitions,
        REGION_CONTROLS,
        MemoryPolicy::PreparedReuse,
    )?;
    let root_control_bytes = Bytes::new(
        align_up(root_control_layout.size(), REQUIRED_ALIGN)
            .ok_or(MemoryError::ArithmeticOverflow)?,
    );

    let frame_layout = control_frame_layout()?;
    let frame_pool_bytes = frame_pool_region_bytes(cap.controls_frames, frame_layout)?;
    let diag_bytes = diagnostics_region_bytes(valid.diagnostics, word_overhead)?;
    let handle_node_bytes = allocation_charge(regional_node_layout::<TracingBridgeHandle>())?;

    let controls_raw = root_control_bytes
        .checked_add(frame_pool_bytes)?
        .checked_add(diag_bytes)?
        .checked_add(handle_node_bytes)?;
    align_up(controls_raw.get(), REQUIRED_ALIGN).ok_or(MemoryError::ArithmeticOverflow)
}

/// Compute exact minimum physical floors for `tracing.spans`, `tracing.controls`, and total segment.
///
/// # Errors
/// Returns `BridgeStatus::Config` for invalid `span_level` or `BridgeStatus::Invalid` /
/// `BridgeStatus::MemoryBudget` for invalid capacities or arithmetic overflow.
pub fn compute_tracing_demand(cap: &CTracingCapacity) -> Result<CTracingDemand, BridgeStatus> {
    let valid = validate_capacity(cap)?;
    compute_demand_for_validated(cap, &valid).map_err(BridgeStatus::from_memory)
}

/// Compute exact partition and total segment floors for an already validated capacity bundle.
fn compute_demand_for_validated(
    cap: &CTracingCapacity,
    valid: &ValidatedTracingCapacity,
) -> Result<CTracingDemand, MemoryError> {
    let word_overhead = word_allocation_overhead()?;
    let min_spans_bytes = min_spans_partition_bytes(valid)?;
    let min_controls_bytes = min_controls_partition_bytes(cap, valid, word_overhead)?;

    let prelim_total = min_controls_bytes
        .checked_add(min_spans_bytes)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let partitions = [
        Partition {
            id: REGION_CONTROLS,
            capacity: Bytes::new(min_controls_bytes),
        },
        Partition {
            id: REGION_SPANS,
            capacity: Bytes::new(min_spans_bytes),
        },
    ];
    let layout = plan_layout_in_mojo(
        prelim_total,
        REQUIRED_ALIGN,
        &partitions,
        REGION_CONTROLS,
        MemoryPolicy::PreparedReuse,
    )?;
    let required_alignment = layout.align().max(REQUIRED_ALIGN);
    let min_total_bytes =
        align_up(layout.size(), required_alignment).ok_or(MemoryError::ArithmeticOverflow)?;

    Ok(CTracingDemand {
        min_total_bytes,
        required_alignment,
        min_spans_bytes,
        min_controls_bytes,
    })
}

/// Validate that the consumer's dedicated tracing segment meets or exceeds the checked demand floor.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` for invalid alignment/overflow or `MemoryError::BudgetExceeded`
/// when any partition or total budget falls below the physical floor.
pub fn validate_segment_budget(
    budget: &CTracingSegmentBudget,
    floor: &CTracingDemand,
) -> Result<(), MemoryError> {
    if !budget.alignment.is_power_of_two() || budget.alignment < floor.required_alignment {
        return Err(MemoryError::InvalidLayout);
    }
    if budget.total_segment_bytes < floor.min_total_bytes {
        return Err(MemoryError::BudgetExceeded {
            required: Bytes::new(floor.min_total_bytes),
            available: Bytes::new(budget.total_segment_bytes),
        });
    }
    if budget.spans_bytes < floor.min_spans_bytes {
        return Err(MemoryError::BudgetExceeded {
            required: Bytes::new(floor.min_spans_bytes),
            available: Bytes::new(budget.spans_bytes),
        });
    }
    if budget.controls_bytes < floor.min_controls_bytes {
        return Err(MemoryError::BudgetExceeded {
            required: Bytes::new(floor.min_controls_bytes),
            available: Bytes::new(budget.controls_bytes),
        });
    }
    let part_sum = budget
        .spans_bytes
        .checked_add(budget.controls_bytes)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    if part_sum > budget.total_segment_bytes {
        return Err(MemoryError::BudgetExceeded {
            required: Bytes::new(part_sum),
            available: Bytes::new(budget.total_segment_bytes),
        });
    }
    let partitions = [
        Partition {
            id: REGION_CONTROLS,
            capacity: Bytes::new(budget.controls_bytes),
        },
        Partition {
            id: REGION_SPANS,
            capacity: Bytes::new(budget.spans_bytes),
        },
    ];
    let _ = plan_layout_in_mojo(
        budget.total_segment_bytes,
        budget.alignment,
        &partitions,
        REGION_CONTROLS,
        MemoryPolicy::PreparedReuse,
    )?;
    Ok(())
}
