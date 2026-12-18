"""Shared zero-heap FFI slot pinning, `RegionAllocator` C-ABI bridge, and cross-runtime wake boxes.

Consolidates the identical `R`-owned FFI bridge primitives used across native bridges
(`asgi`, `effect_tracing`, `effect_otel`, `effect_sql`, `effect_server_identity`, `effect_server_web`)
so every native extension reuses one audited implementation inside consumer-selected `PreparedMemory`.
"""

from std.collections import Array
from std.ffi import c_size_t
from std.utils.lock import BlockingScopedLock, BlockingSpinLock
from ..core.capture import UnsafeAuditedCapture
from .region import RegionAllocator
from .region_allocation import RegionAllocation
from .storage import MemoryError, PreparedMemory, ReturnWaker, SlotLease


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
    exactly once. Uses zero system heap allocations outside `memory`.
    """
    var lease = memory.reserve[_PinnedBox[T]]().initialize(
        _PinnedBox[T](value^)
    )
    var addr = c_size_t(lease.address())
    var box_ptr = Pointer[_PinnedBox[T], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(addr)
    )
    box_ptr[].self_lease = lease^
    return addr


def pinned_ptr[
    T: Movable & Deinitable
](raw: c_size_t) -> Pointer[T, MutUnsafeUntrackedOrigin]:
    """Borrow the pinned `T` payload from a live handle created by `pin_in_memory[T]`.
    """
    var box_ptr = Pointer[_PinnedBox[T], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(raw)
    )
    return Pointer(to=box_ptr[].payload)


def unpin_and_drop[T: Movable & Deinitable](raw: c_size_t):
    """Reclaim the pinned slot, running `T.__deinit__` and returning the cell to `PreparedMemory`.
    """
    if raw == c_size_t(0):
        return
    var box_ptr = Pointer[_PinnedBox[T], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(raw)
    )
    if box_ptr[].self_lease:
        var lease = box_ptr[].self_lease.take()
        _ = lease^


# ---------------------------------------------------------------------------
# 2. Consumer-Owned RegionAllocator C-ABI VTable Bridge
# ---------------------------------------------------------------------------

comptime FfiAllocateFn = def(
    c_size_t, c_size_t, c_size_t, Pointer[Int32, MutUnsafeUntrackedOrigin]
) thin abi(.c) -> c_size_t
comptime FfiDeallocateFn = def(c_size_t, c_size_t, c_size_t, c_size_t) thin abi(
    "C"
)
comptime FfiDropCtxFn = def(c_size_t) thin abi(.c)
comptime FfiWakeFn = def(c_size_t) thin abi(.c)

comptime FFI_STATUS_OK = Int32(0)
comptime FFI_STATUS_MEMORY_BUDGET = Int32(1)
comptime FFI_STATUS_MEMORY_NO_SLOT = Int32(2)
comptime FFI_STATUS_MEMORY_TOO_LARGE = Int32(3)
comptime FFI_STATUS_MEMORY_CLOSED = Int32(4)


@fieldwise_init
struct FfiAllocatorVTable(Copyable, ImplicitlyCopyable, Movable):
    """Exact C-ABI layout matching `mojo_effect_bridge::MojoAllocatorVTable`."""

    var ctx: c_size_t
    var allocate: FfiAllocateFn
    var deallocate: FfiDeallocateFn
    var drop_ctx: FfiDropCtxFn


struct _FfiSegmentBridgeCtx[MaxSlabs: Int](Movable):
    """Holds consumer's dedicated `RegionAllocator` and up to `MaxSlabs` live slab leases.
    """

    var gate: BlockingSpinLock
    var allocator: RegionAllocator
    var addrs: Array[c_size_t, Self.MaxSlabs]
    var slots: Array[Optional[RegionAllocation], Self.MaxSlabs]

    def __init__(out self, var allocator: RegionAllocator):
        self.gate = BlockingSpinLock()
        self.allocator = allocator^
        self.addrs = Array[c_size_t, Self.MaxSlabs](fill=c_size_t(0))
        self.slots = Array[Optional[RegionAllocation], Self.MaxSlabs]()

    def allocate_slab(
        mut self, size: Int, alignment: Int
    ) raises MemoryError -> c_size_t:
        var free_idx = -1
        for i in range(Self.MaxSlabs):
            if self.addrs[i] == c_size_t(0):
                free_idx = i
                break
        if free_idx < 0:
            raise MemoryError(MemoryError.NoSlot, size, 0)
        var alloc = self.allocator.allocate_bytes(size, alignment)
        var addr = c_size_t(Int(alloc.as_span().unsafe_ptr()))
        self.addrs[free_idx] = addr
        self.slots[free_idx] = alloc^
        return addr

    def deallocate_slab(mut self, ptr: c_size_t):
        for i in range(Self.MaxSlabs):
            if self.addrs[i] == ptr:
                self.addrs[i] = c_size_t(0)
                self.slots[i] = None
                return


def _map_ffi_memory_error[
    budget: Int32 = FFI_STATUS_MEMORY_BUDGET,
    no_slot: Int32 = FFI_STATUS_MEMORY_NO_SLOT,
    too_large: Int32 = FFI_STATUS_MEMORY_TOO_LARGE,
    closed: Int32 = FFI_STATUS_MEMORY_CLOSED,
](error: MemoryError) -> Int32:
    if (
        error.code == MemoryError.NoSlot
        or error.code == MemoryError.CapacityExceeded
    ):
        return no_slot
    if (
        error.code == MemoryError.ValueTooLarge
        or error.code == MemoryError.ArithmeticOverflow
    ):
        return too_large
    if error.code == MemoryError.Closed or error.code == MemoryError.Sealed:
        return closed
    return budget


def _ffi_bridge_allocate[
    MaxSlabs: Int,
    ok: Int32 = FFI_STATUS_OK,
    budget: Int32 = FFI_STATUS_MEMORY_BUDGET,
    no_slot: Int32 = FFI_STATUS_MEMORY_NO_SLOT,
    too_large: Int32 = FFI_STATUS_MEMORY_TOO_LARGE,
    closed: Int32 = FFI_STATUS_MEMORY_CLOSED,
](
    ctx: c_size_t,
    size: c_size_t,
    alignment: c_size_t,
    out_err: Pointer[Int32, MutUnsafeUntrackedOrigin],
) abi(.c) -> c_size_t:
    if ctx == c_size_t(0):
        if Int(out_err) != 0:
            out_err[] = closed
        return c_size_t(0)
    var state = pinned_ptr[_FfiSegmentBridgeCtx[MaxSlabs]](ctx)
    var addr: c_size_t
    var err_code = ok
    with BlockingScopedLock(state[].gate):
        try:
            addr = state[].allocate_slab(Int(size), Int(alignment))
        except error:
            err_code = _map_ffi_memory_error[
                budget, no_slot, too_large, closed
            ](error)
            addr = c_size_t(0)
    if Int(out_err) != 0:
        out_err[] = err_code
    return addr


def _ffi_bridge_deallocate[
    MaxSlabs: Int
](ctx: c_size_t, ptr: c_size_t, size: c_size_t, alignment: c_size_t) abi(.c):
    if ctx == c_size_t(0) or ptr == c_size_t(0):
        return
    var state = pinned_ptr[_FfiSegmentBridgeCtx[MaxSlabs]](ctx)
    with BlockingScopedLock(state[].gate):
        state[].deallocate_slab(ptr)


def _ffi_bridge_drop_ctx[MaxSlabs: Int](ctx: c_size_t) abi(.c):
    unpin_and_drop[_FfiSegmentBridgeCtx[MaxSlabs]](ctx)


def export_ffi_region_allocator[
    MaxSlabs: Int,
    ok: Int32 = FFI_STATUS_OK,
    budget: Int32 = FFI_STATUS_MEMORY_BUDGET,
    no_slot: Int32 = FFI_STATUS_MEMORY_NO_SLOT,
    too_large: Int32 = FFI_STATUS_MEMORY_TOO_LARGE,
    closed: Int32 = FFI_STATUS_MEMORY_CLOSED,
](
    segment_allocator: RegionAllocator,
    control_memory: PreparedMemory,
) raises MemoryError -> FfiAllocatorVTable:
    """Export consumer's dedicated `RegionAllocator` as a C-ABI `FfiAllocatorVTable`.

    The bridge context itself is pinned inside `control_memory` (zero heap allocation).
    Ownership transfers to Rust's `MojoRegionAllocator`, which invokes `deallocate` and
    `drop_ctx` once every Rust partition has retired.
    """
    comptime assert MaxSlabs > 0, "MaxSlabs must be positive"
    var cloned = segment_allocator.try_clone()
    var ctx_addr = pin_in_memory[_FfiSegmentBridgeCtx[MaxSlabs]](
        control_memory, _FfiSegmentBridgeCtx[MaxSlabs](cloned^)
    )
    return FfiAllocatorVTable(
        ctx_addr,
        _ffi_bridge_allocate[MaxSlabs, ok, budget, no_slot, too_large, closed],
        _ffi_bridge_deallocate[MaxSlabs],
        _ffi_bridge_drop_ctx[MaxSlabs],
    )


# ---------------------------------------------------------------------------
# 3. Cross-Runtime Wake Boxes (shared across Tokio / ASGI / SQL / Identity)
# ---------------------------------------------------------------------------


struct RustWakeSlot(Movable, UnsafeAuditedCapture):
    """Pre-admitted wake target allowing a Mojo `ReturnWaker` to wake Rust's `WakeBridge`.
    """

    var gate: BlockingSpinLock
    var wake_ctx: c_size_t
    var wake_fn: Optional[FfiWakeFn]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        wake_ctx: c_size_t = c_size_t(0),
        wake_fn: Optional[FfiWakeFn] = None,
    ):
        self.gate = BlockingSpinLock()
        self.wake_ctx = wake_ctx
        self.wake_fn = wake_fn

    def set_target(self, wake_ctx: c_size_t, wake_fn: FfiWakeFn):
        var ptr = Pointer[Self, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self))
        )
        with BlockingScopedLock(ptr[].gate):
            ptr[].wake_ctx = wake_ctx
            ptr[].wake_fn = wake_fn

    def clear_target(self):
        var ptr = Pointer[Self, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self))
        )
        with BlockingScopedLock(ptr[].gate):
            ptr[].wake_ctx = c_size_t(0)
            ptr[].wake_fn = None

    def fire(self):
        var ptr = Pointer[Self, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self))
        )
        var ctx: c_size_t
        var cb: Optional[FfiWakeFn]
        with BlockingScopedLock(ptr[].gate):
            ctx = ptr[].wake_ctx
            cb = ptr[].wake_fn
        if case .some(fn_ptr) = cb:
            if ctx != c_size_t(0):
                fn_ptr(ctx)


def notify_rust_wake_slot(slot: RustWakeSlot):
    slot.fire()


struct MojoWakeBox(Movable):
    """Pinned inside consumer memory so Rust tasks wake Mojo's `ReturnWaker` cleanly.
    """

    var gate: BlockingSpinLock
    var waker: Optional[ReturnWaker]

    def __init__(out self, var waker: Optional[ReturnWaker] = None):
        self.gate = BlockingSpinLock()
        self.waker = waker^

    def install(mut self, var waker: ReturnWaker):
        var prev: Optional[ReturnWaker] = None
        with BlockingScopedLock(self.gate):
            if self.waker:
                prev = self.waker.take()
            self.waker = waker^
        _ = prev^

    def clear(mut self):
        var prev: Optional[ReturnWaker] = None
        with BlockingScopedLock(self.gate):
            if self.waker:
                prev = self.waker.take()
        _ = prev^

    def fire(mut self):
        var target: Optional[ReturnWaker] = None
        with BlockingScopedLock(self.gate):
            if self.waker:
                target = self.waker.take()
        if case .some(ref w) = target:
            w.notify()
        _ = target^


def wake_mojo_from_rust(ctx: c_size_t) abi(.c):
    """C-ABI wake callback waking a pinned `MojoWakeBox`."""
    if ctx == c_size_t(0):
        return
    var box = pinned_ptr[MojoWakeBox](ctx)
    box[].fire()
