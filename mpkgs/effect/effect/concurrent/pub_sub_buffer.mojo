"""Private preallocated subscriber FIFO; the hub owns mutation ordering."""
from .pub_sub_value import PubSubValue
from .queue import QueueShutdown
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.buffer import PreparedValues
from ..memory.storage import MemoryError, PreparedMemory


@fieldwise_init
struct _SubscriberBufferItem[T: Movable & Deinitable](Movable):
    var _value: PubSubValue[Self.T]

    def into_inner(deinit self) -> PubSubValue[Self.T]:
        return self._value^


struct _SubscriberBuffer[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _slots: PreparedValues[Optional[PubSubValue[Self.T]]]
    var _head: Int
    var _count: Int
    var _closed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PubSubValue[Self.T]]()

    def __init__(
        out self, memory: PreparedMemory, capacity: Int
    ) raises MemoryError:
        self._slots = PreparedValues[Optional[PubSubValue[Self.T]]](
            memory, capacity
        )
        for _ in range(capacity):
            self._slots._unsafe_append_reserved(None)
        self._head = 0
        self._count = 0
        self._closed = False

    def __init__(
        out self,
        *,
        var unsafe_slots: PreparedValues[Optional[PubSubValue[Self.T]]],
        unsafe_head: Int,
        unsafe_count: Int,
        unsafe_closed: Bool,
    ):
        # Internal ownership transfer of an already initialized ring.
        self._slots = unsafe_slots^
        self._head = unsafe_head
        self._count = unsafe_count
        self._closed = unsafe_closed

    def detach_discard(mut self) -> Self:
        """Detach under the hub gate; retire the returned owner after unlock."""
        var previous = self._slots^
        var head = self._head
        var count = self._count
        var closed = self._closed
        self._slots = PreparedValues[Optional[PubSubValue[Self.T]]].empty()
        self._head = 0
        self._count = 0
        self._closed = True
        return Self(
            unsafe_slots=previous^,
            unsafe_head=head,
            unsafe_count=count,
            unsafe_closed=closed,
        )

    def capacity(self) -> Int:
        return len(self._slots)

    def size_now(self) -> Int:
        return self._count

    def _next(self, index: Int) -> Int:
        return 0 if index == self.capacity() - 1 else index + 1

    def _tail(self) -> Int:
        # Avoid head+count overflow even at the largest admitted capacity.
        var remaining = self.capacity() - self._head
        return (
            self._head + self._count if self._count
            < remaining else self._count - remaining
        )

    def try_push(
        mut self, var value: PubSubValue[Self.T]
    ) -> Optional[PubSubValue[Self.T]]:
        if self._closed or self._count == self.capacity():
            return value^
        self._slots._unsafe_at(self._tail()) = value^
        self._count += 1
        return None

    def put(
        mut self, var value: PubSubValue[Self.T]
    ) -> Optional[PubSubValue[Self.T]]:
        return self.try_push(value^)

    def try_take_now(mut self) -> Optional[_SubscriberBufferItem[Self.T]]:
        if self._count == 0:
            return None
        var value = self._slots._unsafe_at(self._head).take()
        self._head = self._next(self._head)
        self._count -= 1
        return _SubscriberBufferItem[Self.T](value^)

    def try_replace_oldest_now(
        mut self, var value: PubSubValue[Self.T]
    ) -> Optional[PubSubValue[Self.T]]:
        """Rotate an existing oldest owner; empty open buffers accept directly.

        On a closed buffer the returned owner is the unchanged input. The hub
        preflights open/full state before its DropOldest commit path.
        """
        if self._closed:
            return value^
        if self._count == 0:
            return self.try_push(value^)
        var retired = self._slots._unsafe_at(self._head).take()
        self._head = self._next(self._head)
        self._count -= 1
        self._slots._unsafe_at(self._tail()) = value^
        self._count += 1
        return retired^

    def shutdown_ordinary_now(mut self, mode: QueueShutdown):
        """Close live storage under the hub gate, or mutate a detached owner.

        Drain only marks live storage closed under the hub gate. Discard
        requires exclusively detached storage and runs after hub unlock.
        """
        self._closed = True
        if mode.discard_buffer:
            while self._count:
                var retired = self._slots._unsafe_at(self._head).take()
                self._head = self._next(self._head)
                self._count -= 1
                _ = retired^
