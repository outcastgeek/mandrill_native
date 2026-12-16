"""Explicit allocation authority retaining one selected physical region."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from .storage import PreparedMemory, MemoryError, _Gate
from .layout import MemoryLayout
from .region_allocation import RegionAllocation


struct RegionAllocator(Movable, UnsafeAuditedCapture):
    """Retain a selected R region without adding backing or an allocator loop.

    Clones share the same region identity and physical capacity. Allocation
    retains that region through the returned affine owner; sibling partitions
    in the same root remain distinct allocation authorities.
    """

    var _memory: PreparedMemory
    var _preparation: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()

    def __init__(
        out self, memory: PreparedMemory, *, preparation: Bool = False
    ) raises MemoryError:
        """Retain a sealed bounded execution region, or an open startup region.

        The allocation operation rechecks phase under its admission gate, so
        sealing between capability creation and allocation cannot bypass policy.
        """
        var retained = memory.try_clone()
        var gate = _Gate(retained._unsafe_header)
        var error = PreparedMemory._byte_request_error(
            retained._unsafe_header, 0, 1, preparation
        )
        _ = gate^
        if error:
            raise error.take()
        self._memory = retained^
        self._preparation = preparation

    def __init__(out self, *, clone: Self) raises MemoryError:
        self._memory = clone._memory.try_clone()
        self._preparation = clone._preparation

    @staticmethod
    def preparing(memory: PreparedMemory) raises MemoryError -> Self:
        """Retain startup authority whose new allocations stop at seal."""
        return Self(memory, preparation=True)

    def try_clone(self) raises MemoryError -> Self:
        """Retain the same region and phase without changing its authority."""
        return Self(clone=self)

    def same_owner(self, other: Self) -> Bool:
        """Compare exact region backing, including partition identity."""
        return self._memory.same_backing(other._memory)

    def memory(ref self) -> ref[self] PreparedMemory:
        return self._memory

    def allocate_bytes(
        self, size: Int, alignment: Int = 1
    ) raises MemoryError -> RegionAllocation:
        """Admit initialized bytes from this region under its existing policy.
        """
        return RegionAllocation.allocate(
            self._memory, size, alignment, preparation=self._preparation
        )

    def allocate(
        self, layout: MemoryLayout
    ) raises MemoryError -> RegionAllocation:
        """Allocate the requested layout with the same typed refusal contract.
        """
        return self.allocate_bytes(layout.size(), layout.alignment())
