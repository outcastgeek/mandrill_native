//! Dedicated 7-partition SQL memory layout inside consumer's `Region[SqlSegment]`.
//!
//! Zero `#[global_allocator]` lives here. Every partition is physically disjoint:
//! exhausting one partition (`sql.statements`, `sql.rows`, `sql.sessions`, etc.)
//! produces a typed refusal strictly inside that partition and never steals bytes
//! from any sibling partition or `sql.cleanup`.

use crate::abi::{SqlMemoryReport, SqlSegmentBudget};
use effect::memory::{Bytes, MemoryError, MemoryPolicy, Partition, PreparedMemory, RegionId};
use mojo_effect_bridge::abi::MojoAllocatorVTable;
use mojo_effect_bridge::allocator::{prepare_partitioned_segment, to_abi_usage};

/// Root metadata partition (`MemoryPlan` control table, recipes, work frames, FFI handles).
pub const REGION_SQL_META: RegionId = RegionId::named("sql.meta");
/// Disjoint partition for `PreparedSqlSessionPool` and regional `SqlSessionHandle`s.
pub const REGION_SQL_SESSIONS: RegionId = RegionId::named("sql.sessions");
/// Disjoint partition for `PreparedSqlRowLanes` and regional `SqlCursorHandle`s.
pub const REGION_SQL_ROW_LANES: RegionId = RegionId::named("sql.row_lanes");
/// Disjoint partition for `PreparedSqlStatementPool`.
pub const REGION_SQL_STATEMENTS: RegionId = RegionId::named("sql.statements");
/// Disjoint partition for `PreparedSqlBatchPool`, atomic batch results, and regional fallback batches.
pub const REGION_SQL_BATCHES: RegionId = RegionId::named("sql.batches");
/// Disjoint partition for `PreparedSqlRowsPool<TursoRow>` and regional `SqlRowSet`s.
pub const REGION_SQL_ROWS: RegionId = RegionId::named("sql.rows");
/// Disjoint partition for `PreparedCleanupPool`, `RunFrames` cleanup/cancellation, and `PreparedPanicPool`.
pub const REGION_SQL_CLEANUP: RegionId = RegionId::named("sql.cleanup");

/// Build the 7 physically disjoint `Partition` descriptors from consumer's `SqlSegmentBudget`.
#[must_use]
pub const fn build_sql_partitions(budget: &SqlSegmentBudget) -> [Partition; 7] {
    [
        Partition {
            id: REGION_SQL_META,
            capacity: Bytes::new(budget.meta_bytes),
        },
        Partition {
            id: REGION_SQL_SESSIONS,
            capacity: Bytes::new(budget.sessions_bytes),
        },
        Partition {
            id: REGION_SQL_ROW_LANES,
            capacity: Bytes::new(budget.row_lanes_bytes),
        },
        Partition {
            id: REGION_SQL_STATEMENTS,
            capacity: Bytes::new(budget.statements_bytes),
        },
        Partition {
            id: REGION_SQL_BATCHES,
            capacity: Bytes::new(budget.batches_bytes),
        },
        Partition {
            id: REGION_SQL_ROWS,
            capacity: Bytes::new(budget.rows_bytes),
        },
        Partition {
            id: REGION_SQL_CLEANUP,
            capacity: Bytes::new(budget.cleanup_bytes),
        },
    ]
}

/// Prepare the partitioned `PreparedMemory<'static>` strictly inside consumer's `Region[SqlSegment]`.
///
/// # Errors
/// Propagates `MemoryError` on invalid alignment, undersized total budget, or consumer refusal.
pub fn prepare_sql_segment(
    vtable: MojoAllocatorVTable,
    budget: &SqlSegmentBudget,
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
    let partitions = build_sql_partitions(budget);
    prepare_partitioned_segment(
        vtable,
        budget.total_segment_bytes,
        budget.alignment,
        &partitions,
        REGION_SQL_META,
        MemoryPolicy::BoundedAllocation,
    )
}

/// Snapshot per-partition active, peak, capacity, and refusal metrics across all 7 SQL partitions.
///
/// # Errors
/// Propagates `MemoryError` if a partition id cannot be queried.
pub fn snapshot_sql_memory(
    memory: &PreparedMemory<'static>,
) -> Result<SqlMemoryReport, MemoryError> {
    let report = memory.report();
    Ok(SqlMemoryReport {
        committed_bytes: report.committed.get(),
        root_control_bytes: report.control.get(),
        partition_storage_bytes: report.partition_storage.get(),
        meta: to_abi_usage(memory.usage(REGION_SQL_META)?),
        sessions: to_abi_usage(memory.usage(REGION_SQL_SESSIONS)?),
        row_lanes: to_abi_usage(memory.usage(REGION_SQL_ROW_LANES)?),
        statements: to_abi_usage(memory.usage(REGION_SQL_STATEMENTS)?),
        batches: to_abi_usage(memory.usage(REGION_SQL_BATCHES)?),
        rows: to_abi_usage(memory.usage(REGION_SQL_ROWS)?),
        cleanup: to_abi_usage(memory.usage(REGION_SQL_CLEANUP)?),
    })
}
