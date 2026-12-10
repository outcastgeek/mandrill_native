"""Zero-heap consumer-owned FFI slot pinning, MojoRegionAllocator bridge, and unified memory snapshots."""

from std.collections import Array
from std.ffi import c_size_t
from std.utils.lock import BlockingScopedLock, BlockingSpinLock
from effect import (
    MemoryError,
    MemoryReport,
    MemoryUsage,
    PreparedMemory,
    RegionAllocation,
    RegionAllocator,
    SlotLease,
)
from effect.core.capture import UnsafeAuditedCapture
from .ffi import (
    ASGI_ERR_MEMORY_BUDGET,
    ASGI_ERR_MEMORY_CLOSED,
    ASGI_ERR_MEMORY_NO_SLOT,
    ASGI_ERR_MEMORY_TOO_LARGE,
    ASGI_OK,
    CAsgiAllocatorVTable,
    CAsgiRegionUsage,
    CAsgiRustMemoryReport,
)


# ---------------------------------------------------------------------------
# 1. Zero-heap R-backed FFI slot box (self-retained inside consumer's PreparedMemory)
# ---------------------------------------------------------------------------


struct _PinnedBox[T: Movable & Deinitable](Movable):
    var payload: Self.T
    var self_lease: Optional[SlotLease[Self]]

    def __init__(out self, var payload: Self.T):
        self.payload = payload^
        self.self_lease = None


def pin_in_memory[
    T: Movable & Deinitable
](memory: PreparedMemory, var value: T) raises MemoryError -> c_size_t:
    """Place `value` into one admitted slot of `memory` and return its stable C handle.

    Ownership transfers to the raw handle until `unpin_and_drop[T](handle)` is called
    exactly once. Uses ZERO system heap allocations outside `memory`.
    """
    var lease = memory.reserve[_PinnedBox[T]]().initialize(
        _PinnedBox[T](value^)
    )
    var addr = c_size_t(lease.address())
    var box_ptr = Pointer[_PinnedBox[T], MutUntrackedOrigin](
        unsafe_from_address=Int(addr)
    )
    box_ptr[].self_lease = lease^
    return addr


def pinned_ptr[
    T: Movable & Deinitable
](raw: c_size_t) -> Pointer[T, MutUntrackedOrigin]:
    """Borrow the pinned `T` payload from a live handle created by `pin_in_memory[T]`.
    """
    var box_ptr = Pointer[_PinnedBox[T], MutUntrackedOrigin](
        unsafe_from_address=Int(raw)
    )
    return Pointer(to=box_ptr[].payload)


def unpin_and_drop[T: Movable & Deinitable](raw: c_size_t):
    """Reclaim the pinned slot, running `T.__deinit__` and returning the cell to `PreparedMemory`.
    """
    if raw == c_size_t(0):
        return
    var box_ptr = Pointer[_PinnedBox[T], MutUntrackedOrigin](
        unsafe_from_address=Int(raw)
    )
    if box_ptr[].self_lease:
        var lease = box_ptr[].self_lease.take()
        _ = lease^


# ---------------------------------------------------------------------------
# 2. MojoRegionAllocator export (consumer's dedicated RustServerSegment -> Rust)
# ---------------------------------------------------------------------------


struct _RustSegmentBridgeCtx(Movable):
    """Holds consumer's dedicated `RegionAllocator` + up to 8 live Rust slab leases.
    """

    var gate: BlockingSpinLock
    var allocator: RegionAllocator
    var addrs: Array[c_size_t, 8]
    var slot0: Optional[RegionAllocation]
    var slot1: Optional[RegionAllocation]
    var slot2: Optional[RegionAllocation]
    var slot3: Optional[RegionAllocation]
    var slot4: Optional[RegionAllocation]
    var slot5: Optional[RegionAllocation]
    var slot6: Optional[RegionAllocation]
    var slot7: Optional[RegionAllocation]

    def __init__(out self, var allocator: RegionAllocator):
        self.gate = BlockingSpinLock()
        self.allocator = allocator^
        self.addrs = Array[c_size_t, 8](fill=c_size_t(0))
        self.slot0 = None
        self.slot1 = None
        self.slot2 = None
        self.slot3 = None
        self.slot4 = None
        self.slot5 = None
        self.slot6 = None
        self.slot7 = None

    def _store_slot(mut self, idx: Int, var alloc: RegionAllocation):
        if idx == 0:
            self.slot0 = alloc^
        elif idx == 1:
            self.slot1 = alloc^
        elif idx == 2:
            self.slot2 = alloc^
        elif idx == 3:
            self.slot3 = alloc^
        elif idx == 4:
            self.slot4 = alloc^
        elif idx == 5:
            self.slot5 = alloc^
        elif idx == 6:
            self.slot6 = alloc^
        elif idx == 7:
            self.slot7 = alloc^

    def _clear_slot(mut self, idx: Int):
        if idx == 0:
            self.slot0 = None
        elif idx == 1:
            self.slot1 = None
        elif idx == 2:
            self.slot2 = None
        elif idx == 3:
            self.slot3 = None
        elif idx == 4:
            self.slot4 = None
        elif idx == 5:
            self.slot5 = None
        elif idx == 6:
            self.slot6 = None
        elif idx == 7:
            self.slot7 = None

    def allocate_slab(
        mut self, size: Int, alignment: Int
    ) raises MemoryError -> c_size_t:
        var free_idx = -1
        for i in range(8):
            if self.addrs[i] == c_size_t(0):
                free_idx = i
                break
        if free_idx < 0:
            raise MemoryError(MemoryError.NoSlot, size, 0)
        var alloc = self.allocator.allocate_bytes(size, alignment)
        var addr = c_size_t(Int(alloc.as_span().unsafe_ptr()))
        self.addrs[free_idx] = addr
        self._store_slot(free_idx, alloc^)
        return addr

    def deallocate_slab(mut self, ptr: c_size_t):
        for i in range(8):
            if self.addrs[i] == ptr:
                self.addrs[i] = c_size_t(0)
                self._clear_slot(i)
                return


def _map_memory_error_to_c(error: MemoryError) -> Int32:
    if (
        error.code == MemoryError.NoSlot
        or error.code == MemoryError.CapacityExceeded
    ):
        return ASGI_ERR_MEMORY_NO_SLOT
    if (
        error.code == MemoryError.ValueTooLarge
        or error.code == MemoryError.ArithmeticOverflow
    ):
        return ASGI_ERR_MEMORY_TOO_LARGE
    if error.code == MemoryError.Closed or error.code == MemoryError.Sealed:
        return ASGI_ERR_MEMORY_CLOSED
    return ASGI_ERR_MEMORY_BUDGET


def _bridge_allocate(
    ctx: c_size_t,
    size: c_size_t,
    alignment: c_size_t,
    out_err: Pointer[Int32, MutUntrackedOrigin],
) abi("C") -> c_size_t:
    if ctx == c_size_t(0):
        if Int(out_err) != 0:
            out_err[] = ASGI_ERR_MEMORY_CLOSED
        return c_size_t(0)
    var state = pinned_ptr[_RustSegmentBridgeCtx](ctx)
    var addr: c_size_t
    var err_code = ASGI_OK
    with BlockingScopedLock(state[].gate):
        try:
            addr = state[].allocate_slab(Int(size), Int(alignment))
        except error:
            err_code = _map_memory_error_to_c(error)
            addr = c_size_t(0)
    if Int(out_err) != 0:
        out_err[] = err_code
    return addr


def _bridge_deallocate(
    ctx: c_size_t, ptr: c_size_t, size: c_size_t, alignment: c_size_t
) abi("C"):
    if ctx == c_size_t(0) or ptr == c_size_t(0):
        return
    var state = pinned_ptr[_RustSegmentBridgeCtx](ctx)
    with BlockingScopedLock(state[].gate):
        state[].deallocate_slab(ptr)


def _bridge_drop_ctx(ctx: c_size_t) abi("C"):
    unpin_and_drop[_RustSegmentBridgeCtx](ctx)


def export_region_allocator(
    rust_segment_allocator: RegionAllocator,
    control_memory: PreparedMemory,
) raises MemoryError -> CAsgiAllocatorVTable:
    """Export consumer's dedicated `Region[RustServerSegment]` as `CAsgiAllocatorVTable`.

    The bridge context itself is pinned inside `control_memory` (zero heap allocation).
    Ownership transfers to Rust's `MojoRegionAllocator`, which calls `deallocate` and
    `drop_ctx` once every Rust partition and Tokio owner has retired.
    """
    var cloned = rust_segment_allocator.try_clone()
    var ctx_addr = pin_in_memory[_RustSegmentBridgeCtx](
        control_memory, _RustSegmentBridgeCtx(cloned^)
    )
    return CAsgiAllocatorVTable(
        ctx_addr, _bridge_allocate, _bridge_deallocate, _bridge_drop_ctx
    )


# ---------------------------------------------------------------------------
# 3. Unified Per-Segment Telemetry (Mojo root + Rust 7-partition drill-down)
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
    def audit_capture():
        pass
