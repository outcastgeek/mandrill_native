"""Owned keys and shared physical state for the partition semaphore index."""
from std.utils.lock import BlockingSpinLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.buffer import PreparedValues
from ..memory.storage import PreparedMemory
from .semaphore import (
    Semaphore,
    SemaphoreMemory,
    SemaphoreError,
    PositiveWeight,
)


@fieldwise_init
struct PartitionRefusal[K: Movable & Deinitable](Movable):
    """A failed partition selection retains the caller's original key."""

    var error: SemaphoreError
    var key: Self.K

    def take_key(deinit self) -> Self.K:
        return self.key^


@fieldwise_init
struct _PartitionEntry[K: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var key: Self.K
    var semaphore: Semaphore

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        Semaphore.audit_capture()


struct _PartitionState[K: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var closed: Bool
    var entries: PreparedValues[_PartitionEntry[Self.K]]
    var retirement: Optional[PreparedValues[_PartitionEntry[Self.K]]]
    var semaphores: Optional[SemaphoreMemory]
    var ordinary: Optional[PreparedMemory]
    var capacity: PositiveWeight

    @staticmethod
    @inline(.always)
    def audit_capture():
        _PartitionEntry[Self.K].audit_capture()
        SemaphoreMemory.audit_capture()

    def __init__(
        out self,
        var entries: PreparedValues[_PartitionEntry[Self.K]],
        var retirement: PreparedValues[_PartitionEntry[Self.K]],
        var semaphores: Optional[SemaphoreMemory],
        capacity: PositiveWeight,
        var ordinary: Optional[PreparedMemory] = None,
    ):
        self.gate = BlockingSpinLock()
        self.closed = False
        self.entries = entries^
        self.retirement = retirement^
        self.semaphores = semaphores^
        self.ordinary = ordinary^
        self.capacity = capacity

    def replace_entries(
        mut self, var replacement: PreparedValues[_PartitionEntry[Self.K]]
    ) -> PreparedValues[_PartitionEntry[Self.K]]:
        """Exchange buffers through the concrete state origin under its gate."""
        var previous = self.entries^
        self.entries = replacement^
        return previous^
