"""One admitted shutdown context with bounded off-gate retirement owners."""
from std.sys import size_of, align_of
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    Partition,
    PreparedMemory,
    MemoryError,
    _checked_mul,
)
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


struct _SubscriberBytes:
    pass


struct _RetiredBytes:
    pass


@fieldwise_init
struct _ShutdownRow[S: Movable & Deinitable, V: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var subscribers: PreparedValues[Self.S]
    var retired: PreparedValues[Self.V]

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.V]()

    @staticmethod
    def prepare(
        plan: MemoryPlan, subscribers: Int, retained_values: Int
    ) raises MemoryError -> Self:
        if subscribers < 0 or retained_values < 0:
            raise MemoryError(MemoryError.InvalidRange)
        comptime Subscriber = Self.S
        comptime Value = Self.V
        var subscriber_bytes = (
            plan.partition(
                Partition[_SubscriberBytes](
                    Int(subscribers > 0),
                    max(1, _checked_mul(subscribers, size_of[Subscriber]())),
                    max(CACHE_LINE_ALIGNMENT, align_of[Subscriber]()),
                )
            )
            ^._seal_backing()
        )
        var retired_bytes = (
            plan.partition(
                Partition[_RetiredBytes](
                    Int(retained_values > 0),
                    max(1, _checked_mul(retained_values, size_of[Value]())),
                    max(CACHE_LINE_ALIGNMENT, align_of[Value]()),
                )
            )
            ^._seal_backing()
        )
        return Self.from_memory(
            subscriber_bytes, retired_bytes, subscribers, retained_values
        )

    @staticmethod
    def from_memory(
        subscriber_bytes: PreparedMemory,
        retired_bytes: PreparedMemory,
        subscribers: Int,
        retained_values: Int,
    ) raises MemoryError -> Self:
        """Initialize the row using the exact already-selected array regions."""
        if subscribers < 0 or retained_values < 0:
            raise MemoryError(MemoryError.InvalidRange)
        var staged_subscribers = PreparedValues[Self.S](
            subscriber_bytes, subscribers
        )
        var retired = PreparedValues[Self.V](retired_bytes, retained_values)
        return Self(staged_subscribers^, retired^)

    def clear(mut self):
        """Caller releases the hub gate before retiring any staged owner."""
        while len(self.subscribers):
            var subscriber = self.subscribers.pop()
            _ = subscriber^
        while len(self.retired):
            var retained = self.retired.pop()
            _ = retained^
