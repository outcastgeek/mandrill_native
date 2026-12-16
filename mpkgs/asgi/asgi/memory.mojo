"""Zero-heap consumer-owned FFI slot pinning, MojoRegionAllocator bridge, and unified memory snapshots."""

from std.ffi import c_size_t
from effect import (
    MemoryError,
    MemoryReport,
    MemoryUsage,
    PreparedMemory,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.ffi_bridge import export_ffi_region_allocator
from .errors import AsgiError
from .ffi import (
    ASGI_AWS_LC_ERR_ALREADY_ATTEMPTED,
    ASGI_AWS_LC_ERR_INSUFFICIENT_ALIGNMENT,
    ASGI_AWS_LC_ERR_INVALID,
    ASGI_AWS_LC_ERR_MEMORY_BUDGET,
    ASGI_AWS_LC_ERR_NOT_ACTIVATED,
    ASGI_AWS_LC_ERR_UNSUPPORTED_TARGET,
    ASGI_AWS_LC_OK,
    ASGI_ERR_MEMORY_BUDGET,
    ASGI_ERR_MEMORY_CLOSED,
    ASGI_ERR_MEMORY_NO_SLOT,
    ASGI_ERR_MEMORY_TOO_LARGE,
    ASGI_OK,
    CAsgiAllocatorVTable,
    CAsgiProgramAllocatorUsage,
    CAsgiRegionUsage,
    CAsgiRustMemoryReport,
    CSqlAwsLcAllocatorUsage,
    ffi_activate_rust_global_allocator,
    ffi_install_aws_lc_on_active_allocator,
    ffi_rust_global_allocator_usage,
    ffi_sql_aws_lc_allocator_usage,
)


# ---------------------------------------------------------------------------
# 1. MojoRegionAllocator export (consumer's dedicated RustServerSegment -> Rust)
# ---------------------------------------------------------------------------


# `MemoryPlan::prepare_in` allocates exactly 1 contiguous slab from `MojoRegionAllocator`.
comptime _RUST_SEGMENT_SLABS = 1


def export_region_allocator(
    rust_segment_allocator: RegionAllocator,
    control_memory: PreparedMemory,
) raises MemoryError -> CAsgiAllocatorVTable:
    """Export consumer's dedicated `Region[RustServerSegment]` as `CAsgiAllocatorVTable`.

    The bridge context itself is pinned inside `control_memory` (zero heap allocation).
    Ownership transfers to Rust's `MojoRegionAllocator`, which calls `deallocate` and
    `drop_ctx` once every Rust partition and Tokio owner has retired.
    """
    var vt = export_ffi_region_allocator[
        _RUST_SEGMENT_SLABS,
        ASGI_OK,
        ASGI_ERR_MEMORY_BUDGET,
        ASGI_ERR_MEMORY_NO_SLOT,
        ASGI_ERR_MEMORY_TOO_LARGE,
        ASGI_ERR_MEMORY_CLOSED,
    ](rust_segment_allocator, control_memory)
    return CAsgiAllocatorVTable(vt.ctx, vt.allocate, vt.deallocate, vt.drop_ctx)


# ---------------------------------------------------------------------------
# 2. Unified Per-Segment Telemetry (Mojo root + Rust 7-partition drill-down)
# ---------------------------------------------------------------------------


@fieldwise_init
struct AsgiRustPartitionUsage(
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
    def from_c(raw: CAsgiRegionUsage) -> Self:
        return Self(
            Int(raw.capacity_bytes),
            Int(raw.active_bytes),
            Int(raw.peak_bytes),
            Int(raw.refusals),
        )


@fieldwise_init
struct AsgiRustMemorySnapshot(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var committed_bytes: Int
    var root_control_bytes: Int
    var partition_storage_bytes: Int
    var host_meta: AsgiRustPartitionUsage
    var tokio: AsgiRustPartitionUsage
    var requests: AsgiRustPartitionUsage
    var bodies: AsgiRustPartitionUsage
    var websocket: AsgiRustPartitionUsage
    var bridge: AsgiRustPartitionUsage
    var process: AsgiRustPartitionUsage

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CAsgiRustMemoryReport) -> Self:
        return Self(
            Int(raw.committed_bytes),
            Int(raw.root_control_bytes),
            Int(raw.partition_storage_bytes),
            AsgiRustPartitionUsage.from_c(raw.host_meta),
            AsgiRustPartitionUsage.from_c(raw.tokio),
            AsgiRustPartitionUsage.from_c(raw.requests),
            AsgiRustPartitionUsage.from_c(raw.bodies),
            AsgiRustPartitionUsage.from_c(raw.websocket),
            AsgiRustPartitionUsage.from_c(raw.bridge),
            AsgiRustPartitionUsage.from_c(raw.process),
        )


@fieldwise_init
struct AsgiMemorySnapshot(Copyable, Movable, UnsafeAuditedCapture):
    """Unified whole-program memory telemetry without double-counting nested Rust segments.
    """

    var mojo_root: MemoryReport
    var rust_segment_outer: MemoryUsage
    var asgi_driver: MemoryUsage
    var asgi_payload: MemoryUsage
    var asgi_cleanup: MemoryUsage
    var rust_inner: AsgiRustMemorySnapshot

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


# ---------------------------------------------------------------------------
# 3. Optional Executable-Root ProgramAllocator & AWS-LC Native Allocator Bindings
# Only invoked by final consumer executables linking `libasgi_rust_program_allocator.a`.
# ---------------------------------------------------------------------------


@fieldwise_init
struct AsgiProgramAllocatorUsage(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Unified usage snapshot for the optional executable-root Rust `ProgramAllocator`.
    """

    var allocation_calls: Int
    var refused_calls: Int
    var deallocation_calls: Int
    var live_payload_bytes: Int
    var high_water_payload_bytes: Int
    var bootstrap_reserved_bytes: Int
    var process_reserved_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CAsgiProgramAllocatorUsage) -> Self:
        return Self(
            Int(raw.allocation_calls),
            Int(raw.refused_calls),
            Int(raw.deallocation_calls),
            Int(raw.live_payload_bytes),
            Int(raw.high_water_payload_bytes),
            Int(raw.bootstrap_reserved_bytes),
            Int(raw.process_reserved_bytes),
        )


@fieldwise_init
struct SqlAwsLcAllocatorUsage(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Unified usage snapshot combining `ProgramAllocator` and native AWS-LC counters.
    """

    var allocation_calls: Int
    var refused_calls: Int
    var deallocation_calls: Int
    var live_payload_bytes: Int
    var high_water_payload_bytes: Int
    var bootstrap_reserved_bytes: Int
    var process_reserved_bytes: Int
    var native_aws_lc_allocation_calls: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CSqlAwsLcAllocatorUsage) -> Self:
        return Self(
            Int(raw.allocation_calls),
            Int(raw.refused_calls),
            Int(raw.deallocation_calls),
            Int(raw.live_payload_bytes),
            Int(raw.high_water_payload_bytes),
            Int(raw.bootstrap_reserved_bytes),
            Int(raw.process_reserved_bytes),
            Int(raw.native_aws_lc_allocation_calls),
        )


def _map_aws_lc_status(status: Int32) -> AsgiError:
    if (
        status == ASGI_AWS_LC_ERR_INVALID
        or status == ASGI_AWS_LC_ERR_ALREADY_ATTEMPTED
    ):
        return AsgiError.invalid()
    if (
        status == ASGI_AWS_LC_ERR_UNSUPPORTED_TARGET
        or status == ASGI_AWS_LC_ERR_INSUFFICIENT_ALIGNMENT
        or status == ASGI_AWS_LC_ERR_NOT_ACTIVATED
    ):
        return AsgiError.config()
    if status == ASGI_AWS_LC_ERR_MEMORY_BUDGET:
        return AsgiError.from_status(AsgiError.MemoryBudget)
    return AsgiError.defect()


def activate_rust_global_allocator(
    process_segment_allocator: RegionAllocator,
    control_memory: PreparedMemory,
    total_bytes: Int,
    alignment: Int,
) raises AsgiError:
    """Activate the optional executable-root `ProgramAllocator` inside a consumer `R` segment.

    Requires the final executable to link `libasgi_rust_program_allocator.a`.
    Never call from library code.
    """
    if total_bytes <= 0 or alignment <= 0 or (alignment & (alignment - 1)) != 0:
        raise AsgiError.invalid()
    var vtable: CAsgiAllocatorVTable
    try:
        vtable = export_region_allocator(
            process_segment_allocator, control_memory
        )
    except err:
        raise AsgiError.from_memory(err)
    var status = ffi_activate_rust_global_allocator(
        vtable, c_size_t(total_bytes), c_size_t(alignment)
    )
    if status != ASGI_OK:
        raise AsgiError.from_status(status)


def rust_global_allocator_usage() raises AsgiError -> AsgiProgramAllocatorUsage:
    """Snapshot optional executable-root `ProgramAllocator` counters.

    Requires the final executable to link `libasgi_rust_program_allocator.a`.
    """
    var raw = CAsgiProgramAllocatorUsage.zeroed()
    var status = ffi_rust_global_allocator_usage(raw)
    if status != ASGI_OK:
        raise AsgiError.from_status(status)
    return AsgiProgramAllocatorUsage.from_c(raw)


def install_aws_lc_on_active_allocator() raises AsgiError:
    """Install AWS-LC native allocator callbacks onto the active `ProgramAllocator`.

    Requires `activate_rust_global_allocator` to have succeeded with
    `alignment >= AWS_LC_REQUIRED_ALIGNMENT` and the final executable to link
    `libasgi_rust_program_allocator.a` built with `--features aws-lc-allocator`.
    """
    var status = ffi_install_aws_lc_on_active_allocator()
    if status != ASGI_AWS_LC_OK:
        raise _map_aws_lc_status(status)


def sql_aws_lc_allocator_usage() raises AsgiError -> SqlAwsLcAllocatorUsage:
    """Snapshot unified `ProgramAllocator` + native AWS-LC counters.

    Requires the final executable to link `libasgi_rust_program_allocator.a`
    built with `--features aws-lc-allocator`.
    """
    var raw = CSqlAwsLcAllocatorUsage.zeroed()
    var status = ffi_sql_aws_lc_allocator_usage(raw)
    if status != ASGI_AWS_LC_OK:
        raise _map_aws_lc_status(status)
    return SqlAwsLcAllocatorUsage.from_c(raw)
