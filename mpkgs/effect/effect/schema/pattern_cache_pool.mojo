"""Preinitialized real cache owners with exclusive regional checkout."""
from std.sys import size_of, align_of
from ..memory.storage import (
    MemoryPlan,
    Partition,
    Region,
    PreparedMemory,
    SlotPool,
    PoolLease,
    MemoryError,
    _Header,
)
from ..core.capture import UnsafeAuditedCapture, require_owned_capture


struct _PatternCacheRecords[C: Movable & Deinitable]:
    pass


def _physical_count(count: UInt) raises MemoryError -> Int:
    if count > UInt(Int.max):
        raise MemoryError(MemoryError.ArithmeticOverflow)
    return Int(count)


@fieldwise_init
struct PreparedPatternCaches[C: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Each row owns a fully initialized backend cache, never a stand-in permit.

    Factory failure uses SlotPool's existing reverse initialization rollback.
    Checked-out rows stay alive through their lease after the final service
    owner retires. Return preserves the same initialized backend cache for reuse.
    """

    var _pool: SlotPool[Self.C]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()

    @staticmethod
    def alignment() -> Int:
        return max(align_of[_Header](), align_of[Self.C]())

    @staticmethod
    def storage_bytes(caches: UInt) raises MemoryError -> Int:
        return PreparedMemory.storage_bytes(
            _physical_count(caches), size_of[Self.C](), Self.alignment()
        )

    @staticmethod
    def from_region[
        Tag: AnyType, F: def(Int) raises MemoryError -> Self.C
    ](var region: Region[Tag], initialize: F) raises MemoryError -> Self:
        return Self(region^.prepare_pool[Self.C](initialize))

    @staticmethod
    def prepare[
        F: def(Int) raises MemoryError -> Self.C
    ](plan: MemoryPlan, caches: UInt, initialize: F) raises MemoryError -> Self:
        var count = _physical_count(caches)
        var region = plan.partition(
            Partition[_PatternCacheRecords[Self.C]](
                count, size_of[Self.C](), Self.alignment()
            )
        )
        return Self.from_region(region^, initialize)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._pool.try_clone())

    def checkout(self) raises MemoryError -> PoolLease[Self.C]:
        return self._pool.try_checkout()
