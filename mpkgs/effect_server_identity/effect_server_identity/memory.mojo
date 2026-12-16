"""Consumer-owned regional memory bridge, FFI slot pinning, wake box, and 6-partition Identity telemetry."""

from effect import MemoryError, PreparedMemory, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.ffi_bridge import (
    MojoWakeBox,
    export_ffi_region_allocator,
    pin_in_memory,
    pinned_ptr,
    unpin_and_drop,
    wake_mojo_from_rust,
    wake_mojo_from_rust as _wake_identity_from_rust,
)
from .ffi import (
    CIdentityAllocatorVTable,
    CIdentityMemoryReport,
    CIdentityRegionUsage,
    IDENTITY_ERR_MEMORY_BUDGET,
    IDENTITY_ERR_MEMORY_CLOSED,
    IDENTITY_ERR_MEMORY_NO_SLOT,
    IDENTITY_ERR_MEMORY_TOO_LARGE,
    IDENTITY_OK,
)

comptime _IdentityWakeBox = MojoWakeBox
# `prepare_identity_segment` reserves exactly one contiguous `MemoryPlan` backing slab.
comptime _IDENTITY_SEGMENT_SLABS = 1


def export_identity_region_allocator(
    segment_allocator: RegionAllocator,
    control_memory: PreparedMemory,
) raises MemoryError -> CIdentityAllocatorVTable:
    """Export consumer's dedicated `Region[IdentitySegment]` as `CIdentityAllocatorVTable`.
    """
    var vt = export_ffi_region_allocator[
        _IDENTITY_SEGMENT_SLABS,
        IDENTITY_OK,
        IDENTITY_ERR_MEMORY_BUDGET,
        IDENTITY_ERR_MEMORY_NO_SLOT,
        IDENTITY_ERR_MEMORY_TOO_LARGE,
        IDENTITY_ERR_MEMORY_CLOSED,
    ](segment_allocator, control_memory)
    return CIdentityAllocatorVTable(
        vt.ctx, vt.allocate, vt.deallocate, vt.drop_ctx
    )


@fieldwise_init
struct IdentityPartitionUsage(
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
    def from_c(raw: CIdentityRegionUsage) -> Self:
        return Self(
            Int(raw.capacity_bytes),
            Int(raw.active_bytes),
            Int(raw.peak_bytes),
            Int(raw.refusals),
        )


@fieldwise_init
struct IdentityMemorySnapshot(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Per-partition active, peak, capacity, and refusal metrics across all 6 Identity partitions.
    """

    var committed_bytes: Int
    var root_control_bytes: Int
    var partition_storage_bytes: Int
    var meta: IdentityPartitionUsage
    var admission: IdentityPartitionUsage
    var crypto: IdentityPartitionUsage
    var invocations: IdentityPartitionUsage
    var security_records: IdentityPartitionUsage
    var records: IdentityPartitionUsage

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CIdentityMemoryReport) -> Self:
        return Self(
            Int(raw.committed_bytes),
            Int(raw.root_control_bytes),
            Int(raw.partition_storage_bytes),
            IdentityPartitionUsage.from_c(raw.meta),
            IdentityPartitionUsage.from_c(raw.admission),
            IdentityPartitionUsage.from_c(raw.crypto),
            IdentityPartitionUsage.from_c(raw.invocations),
            IdentityPartitionUsage.from_c(raw.security_records),
            IdentityPartitionUsage.from_c(raw.records),
        )
