"""Zero-heap consumer-owned FFI slot pinning, MojoRegionAllocator bridge, and 7-partition SQL telemetry."""

from effect import MemoryError, PreparedMemory, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.ffi_bridge import (
    export_ffi_region_allocator,
    pin_in_memory,
    pinned_ptr,
    unpin_and_drop,
)
from .ffi import (
    CMojoAllocatorVTable,
    CMojoRegionUsage,
    CSqlMemoryReport,
    SQL_ERR_MEMORY_BUDGET,
    SQL_ERR_MEMORY_CLOSED,
    SQL_ERR_MEMORY_NO_SLOT,
    SQL_ERR_MEMORY_TOO_LARGE,
    SQL_OK,
)


# Exact slab count requested by `prepare_partitioned_segment` from `MojoRegionAllocator` (1 contiguous slab).
comptime _SQL_SEGMENT_SLABS = 1


def export_sql_region_allocator(
    segment_allocator: RegionAllocator,
    control_memory: PreparedMemory,
) raises MemoryError -> CMojoAllocatorVTable:
    """Export consumer's dedicated `Region[SqlSegment]` as `CMojoAllocatorVTable`.
    """
    var vt = export_ffi_region_allocator[
        _SQL_SEGMENT_SLABS,
        SQL_OK,
        SQL_ERR_MEMORY_BUDGET,
        SQL_ERR_MEMORY_NO_SLOT,
        SQL_ERR_MEMORY_TOO_LARGE,
        SQL_ERR_MEMORY_CLOSED,
    ](segment_allocator, control_memory)
    return CMojoAllocatorVTable(vt.ctx, vt.allocate, vt.deallocate, vt.drop_ctx)


@fieldwise_init
struct SqlPartitionUsage(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var capacity_bytes: Int
    var active_bytes: Int
    var peak_bytes: Int
    var refusals: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CMojoRegionUsage) -> Self:
        return Self(
            Int(raw.capacity_bytes),
            Int(raw.active_bytes),
            Int(raw.peak_bytes),
            Int(raw.refusals),
        )


@fieldwise_init
struct SqlMemorySnapshot(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Per-partition active, peak, capacity, and refusal metrics across all 7 SQL partitions.
    """

    var committed_bytes: Int
    var root_control_bytes: Int
    var partition_storage_bytes: Int
    var meta: SqlPartitionUsage
    var sessions: SqlPartitionUsage
    var row_lanes: SqlPartitionUsage
    var statements: SqlPartitionUsage
    var batches: SqlPartitionUsage
    var rows: SqlPartitionUsage
    var cleanup: SqlPartitionUsage

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CSqlMemoryReport) -> Self:
        return Self(
            Int(raw.committed_bytes),
            Int(raw.root_control_bytes),
            Int(raw.partition_storage_bytes),
            SqlPartitionUsage.from_c(raw.meta),
            SqlPartitionUsage.from_c(raw.sessions),
            SqlPartitionUsage.from_c(raw.row_lanes),
            SqlPartitionUsage.from_c(raw.statements),
            SqlPartitionUsage.from_c(raw.batches),
            SqlPartitionUsage.from_c(raw.rows),
            SqlPartitionUsage.from_c(raw.cleanup),
        )
