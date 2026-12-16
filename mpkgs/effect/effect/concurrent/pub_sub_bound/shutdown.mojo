"""Finite shutdown scratch inventory and checked binding to an existing hub."""
from std.sys import size_of, align_of
from ..pub_sub import PreparedPubSub, PubSubShutdown, PubSubError, _Subscriber
from ..pub_sub_value import PubSubValue
from ..pub_sub_capacity import PubSubShutdownCapacity, native_count
from .shutdown_rows import _ShutdownRow
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    Partition,
    SlotPool,
    PoolLease,
    MemoryError,
    SharedSlot,
)
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


struct _ShutdownRows:
    pass


comptime _BoundShutdownRow[T: Movable & Deinitable] = _ShutdownRow[
    SharedSlot[_Subscriber[T]], PubSubValue[T]
]


@fieldwise_init
struct PubSubShutdownMemory[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var rows: SlotPool[_BoundShutdownRow[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_BoundShutdownRow[Self.T]]()

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: PubSubShutdownCapacity
    ) raises MemoryError -> Self:
        var operations = native_count(capacity.operations)
        var subscribers = native_count(capacity.subscribers)
        var retired = native_count(capacity.retired_values)
        var region = plan.partition(
            Partition[_ShutdownRows](
                operations,
                size_of[_BoundShutdownRow[Self.T]](),
                max(
                    CACHE_LINE_ALIGNMENT, align_of[_BoundShutdownRow[Self.T]]()
                ),
            )
        )

        def create(
            index: Int,
        ) raises MemoryError {
            imm plan, subscribers, retired
        } -> _BoundShutdownRow[Self.T]:
            _ = index
            return _BoundShutdownRow[Self.T].prepare(plan, subscribers, retired)

        var rows = region^.prepare_pool[_BoundShutdownRow[Self.T]](create)
        return Self(rows^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.rows.try_clone())

    def bind(
        self, hub: PreparedPubSub[Self.T]
    ) raises MemoryError -> PubSubShutdownStorage[Self.T]:
        return PubSubShutdownStorage[Self.T](
            hub.try_clone(), self.rows.try_clone()
        )


@fieldwise_init
struct PubSubShutdownStorage[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var hub: PreparedPubSub[Self.T]
    var rows: SlotPool[_BoundShutdownRow[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedPubSub[Self.T]]()
        require_owned_capture[_BoundShutdownRow[Self.T]]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.hub.try_clone(), self.rows.try_clone())

    def shutdown_now(self, mode: PubSubShutdown) raises PubSubError -> Bool:
        var row: PoolLease[_BoundShutdownRow[Self.T]]
        try:
            row = self.rows.try_checkout()
        except error:
            if self.hub.is_shutdown():
                return False
            raise PubSubError(PubSubError.memory_refused, error^)
        var changed: Bool
        try:
            changed = self.hub.shutdown_in(
                mode, row.value().subscribers, row.value().retired
            )
        except error:
            # The core staging call has released its gate. Drop retained owners
            # before returning this exclusive row to its actual pool.
            row.value().clear()
            raise error^
        row.value().clear()
        return changed
