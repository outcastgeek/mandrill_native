"""Checked startup geometry for one process allocator's bounded memory root.

The budget includes the externally embedded Adapter and the slab's complete
storage_bytes charge. The backing allocator receives exactly that slab charge;
native allocator bookkeeping outside its requested block is not reported as
committed by the existing PreparedMemory contract.
"""
from std.sys import size_of
from .storage import PreparedMemory, MemoryError, _checked_add, _aligned


def _fits(
    capacity: Int, available: Int, slot_bytes: Int, alignment: Int
) raises MemoryError -> Bool:
    try:
        return (
            PreparedMemory.storage_bytes(capacity, slot_bytes, alignment)
            <= available
        )
    except error:
        # Every term is nonnegative: overflowing a candidate's geometry proves
        # that it cannot fit this representable budget. Smaller candidates may.
        if error.code == MemoryError.ArithmeticOverflow:
            return False
        raise error^


def prepare_process_root[
    Adapter: AnyType
](
    total_bytes: Int,
    slot_bytes: Int = 256,
    alignment: Int = 4096,
) raises MemoryError -> PreparedMemory:
    """Prepare the largest positive cell count within the complete byte budget.

    Adapter storage is external to the slab. The requested payload width is
    preserved, including zero-sized cells' existing distinct-identity stride.
    All layout checks and search arithmetic precede the sole backing allocation.
    """
    if total_bytes < 0:
        raise MemoryError(MemoryError.InvalidLayout, total_bytes, 0)
    var minimum_root = PreparedMemory.storage_bytes(1, slot_bytes, alignment)
    var minimum = _checked_add(size_of[Adapter](), minimum_root)
    if total_bytes < minimum:
        raise MemoryError(MemoryError.BudgetExceeded, minimum, total_bytes)
    var available = total_bytes - size_of[Adapter]()
    var stride = _aligned(slot_bytes, alignment)
    if stride == 0:
        stride = alignment
    var low = 1
    var high = available // stride
    var capacity = 0
    while low <= high:
        var candidate = low + (high - low) // 2
        if _fits(candidate, available, slot_bytes, alignment):
            capacity = candidate
            if candidate == high:
                break
            low = candidate + 1
        else:
            high = candidate - 1
    if capacity == 0:
        raise MemoryError(MemoryError.BudgetExceeded, minimum, total_bytes)
    var root = PreparedMemory(capacity, slot_bytes, alignment, bounded=True)
    root.seal()
    return root^
