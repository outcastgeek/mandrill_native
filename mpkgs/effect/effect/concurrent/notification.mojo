"""Reusable, versioned broadcast registrations."""
from std.atomic import Atomic, Ordering
from std.sys import size_of
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture
from ..memory.layout import MemoryLayout
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    BorrowedMemory,
    MemoryError,
    SharedSlot,
    SlotPool,
    PoolLease,
    SlotLease,
    ReturnWaker,
    _data,
)
from ..runtime.wake import _RunWake


struct _NotificationListener(Movable, UnsafeAuditedCapture):
    var active: Bool
    var epoch: UInt64
    var notified: Bool
    var target: Optional[ReturnWaker]
    var next: Optional[Pointer[_NotificationListener, MutUnsafeUntrackedOrigin]]
    var previous: Optional[Pointer[_NotificationListener, MutUnsafeUntrackedOrigin]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        self.active = False
        self.epoch = 0
        self.notified = False
        self.target = None
        self.next = None
        self.previous = None


struct _NotificationState(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var epoch: Atomic[UInt64]
    var listeners: Optional[SlotPool[_NotificationListener]]
    var capacity: Int
    var ordinary: Optional[PreparedMemory]
    var first: Optional[Pointer[_NotificationListener, MutUnsafeUntrackedOrigin]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Registrations retain this state and their listener cells. Dynamic
        # links are nonowning, traversed and removed only under this gate.
        pass

    def __init__(
        out self,
        var listeners: Optional[SlotPool[_NotificationListener]],
        capacity: Int,
        var ordinary: Optional[PreparedMemory] = None,
    ):
        self.gate = BlockingSpinLock()
        self.epoch = Atomic[UInt64](0)
        self.listeners = listeners^
        self.capacity = capacity
        self.ordinary = ordinary^
        self.first = None


@fieldwise_init
struct Notification(Movable, UnsafeAuditedCapture):
    var _owner: SharedSlot[_NotificationState]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def state_layout() -> MemoryLayout:
        return MemoryLayout.of[_NotificationState]()

    @staticmethod
    def listener_storage_bytes(listeners: Int) raises MemoryError -> Int:
        return PreparedMemory.storage_bytes(
            listeners, size_of[_NotificationListener](), CACHE_LINE_ALIGNMENT
        )

    @staticmethod
    def prepare(
        memory: PreparedMemory, listeners: Int
    ) raises MemoryError -> Self:
        var width = Self.listener_storage_bytes(listeners)
        var state = memory.reserve[_NotificationState]()
        var bytes = memory.allocate_bytes(width, CACHE_LINE_ALIGNMENT)
        var pointer = Pointer[UInt8, MutUnsafeUntrackedOrigin](
            unsafe_from_address=bytes.address()
        )
        var borrowed = BorrowedMemory[MutUnsafeUntrackedOrigin](
            pointer,
            len(bytes),
            listeners,
            size_of[_NotificationListener](),
            CACHE_LINE_ALIGNMENT,
        )
        var backing = borrowed^._unsafe_into_memory()
        bytes^._unsafe_transfer_to_plan(backing._unsafe_header)

        def initialize(index: Int) raises MemoryError -> _NotificationListener:
            return _NotificationListener()

        var pool = SlotPool[_NotificationListener](
            unsafe_memory=backing^, factory=initialize
        )
        return Self(
            state
            ^.initialize(_NotificationState(Optional(pool^), listeners)).share()
        )

    @staticmethod
    def ordinary(memory: PreparedMemory) raises MemoryError -> Self:
        var authority = memory.try_clone()
        var state = memory.reserve[_NotificationState]()
        return Self(
            state
            ^.initialize(
                _NotificationState(None, 0, Optional(authority^))
            ).share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def epoch(self) -> UInt64:
        return self._owner.value().epoch.load[ordering=Ordering.acquire]()

    def subscribe(self) raises MemoryError -> NotificationRegistration:
        var owner = self._owner.try_clone()
        var state = owner._unsafe_mut_pointer()
        if state[].listeners:
            var listener = state[].listeners.value().try_checkout()
            with BlockingScopedLock(state[].gate):
                listener.value().active = True
                listener.value().epoch = state[].epoch.load[
                    ordering=Ordering.relaxed
                ]()
                listener.value().notified = False
            return NotificationRegistration(owner^, Optional(listener^), None)
        var listener = (
            state[]
            .ordinary.value()
            .reserve[_NotificationListener]()
            .initialize(_NotificationListener())
        )
        var pointer = Pointer[_NotificationListener, MutUnsafeUntrackedOrigin](
            unsafe_from_address=listener.address()
        )
        with BlockingScopedLock(state[].gate):
            pointer[].active = True
            pointer[].epoch = state[].epoch.load[ordering=Ordering.relaxed]()
            pointer[].next = state[].first
            if state[].first:
                state[].first.value()[].previous = pointer
            state[].first = pointer
        return NotificationRegistration(owner^, None, Optional(listener^))

    def notify_all(self):
        comptime _NOTIFY_BATCH = 16
        var state = self._owner._unsafe_mut_pointer()
        var batch = Array[Optional[ReturnWaker], _NOTIFY_BATCH]()
        if state[].ordinary:
            var count = 0
            var more = False
            # Mark membership and extract the first batch under one gate.
            with BlockingScopedLock(state[].gate):
                var epoch = state[].epoch.load[ordering=Ordering.relaxed]()
                if epoch != UInt64.max:
                    epoch += 1
                    state[].epoch.store[ordering=Ordering.release](epoch)
                var cursor = state[].first
                while cursor:
                    ref listener = cursor.value()[]
                    if listener.active and (
                        listener.epoch < epoch or epoch == UInt64.max
                    ):
                        listener.epoch = epoch
                        if listener.target:
                            if count < _NOTIFY_BATCH:
                                batch[count] = listener.target.take()
                                count += 1
                                listener.notified = False
                            else:
                                listener.notified = True
                                more = True
                        else:
                            listener.notified = True
                    elif listener.notified and listener.target:
                        if count < _NOTIFY_BATCH:
                            batch[count] = listener.target.take()
                            count += 1
                            listener.notified = False
                        else:
                            more = True
                    cursor = listener.next
            for index in range(count):
                var target = batch[index].take()
                target.notify()
                _ = target^
            while more:
                count = 0
                more = False
                with BlockingScopedLock(state[].gate):
                    var cursor = state[].first
                    while cursor:
                        ref listener = cursor.value()[]
                        if listener.notified and listener.target:
                            if count < _NOTIFY_BATCH:
                                batch[count] = listener.target.take()
                                count += 1
                                listener.notified = False
                            else:
                                more = True
                                break
                        cursor = listener.next
                for index in range(count):
                    var target = batch[index].take()
                    target.notify()
                    _ = target^
            _ = self._owner
            return
        # The state retains the entire initialized pool. Taking targets in
        # batches under the gate allows callback dispatch and destruction after
        # unlock. An arm following this event belongs to the next round.
        var capacity = state[].capacity
        var cursor = 0
        var epoch = UInt64(0)
        var initialized = False
        while True:
            var count = 0
            with BlockingScopedLock(state[].gate):
                if not initialized:
                    epoch = state[].epoch.load[ordering=Ordering.relaxed]()
                    if epoch != UInt64.max:
                        epoch += 1
                        state[].epoch.store[ordering=Ordering.release](epoch)
                    initialized = True
                while cursor < capacity:
                    ref listener = _data(
                        state[].listeners.value()._unsafe_memory._unsafe_header,
                        cursor,
                    ).unsafe_bitcast[_NotificationListener]()[]
                    cursor += 1
                    if listener.active and (
                        listener.epoch < epoch or epoch == UInt64.max
                    ):
                        listener.epoch = epoch
                        listener.notified = True
                        if listener.target:
                            batch[count] = listener.target.take()
                            count += 1
                            if count == _NOTIFY_BATCH:
                                break
            for index in range(count):
                var target = batch[index].take()
                target.notify()
                _ = target^
            if cursor >= capacity:
                break
        _ = self._owner


@fieldwise_init
struct NotificationRegistration(Movable, UnsafeAuditedCapture):
    var _owner: SharedSlot[_NotificationState]
    var _listener: Optional[PoolLease[_NotificationListener]]
    var _ordinary_listener: Optional[SlotLease[_NotificationListener]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __deinit__(deinit self):
        self.detach()
        if self._ordinary_listener:
            var state = self._owner._unsafe_mut_pointer()
            var pointer = self._pointer()
            with BlockingScopedLock(state[].gate):
                if pointer[].previous:
                    pointer[].previous.value()[].next = pointer[].next
                else:
                    state[].first = pointer[].next
                if pointer[].next:
                    pointer[].next.value()[].previous = pointer[].previous
                pointer[].previous = None
                pointer[].next = None
        _ = self._listener^
        _ = self._ordinary_listener^
        _ = self._owner^

    def _pointer(self) -> Pointer[_NotificationListener, MutUnsafeUntrackedOrigin]:
        if self._listener:
            return Pointer[_NotificationListener, MutUnsafeUntrackedOrigin](
                unsafe_from_address=self._listener.value().address()
            )
        return Pointer[_NotificationListener, MutUnsafeUntrackedOrigin](
            unsafe_from_address=self._ordinary_listener.value().address()
        )

    def reset(self) -> UInt64:
        """Detach readiness and start a new observation at the current epoch."""
        var state = self._owner._unsafe_mut_pointer()
        var pending: Optional[ReturnWaker] = None
        var epoch: UInt64
        with BlockingScopedLock(state[].gate):
            var pointer = self._pointer()
            if pointer[].target:
                pending = pointer[].target.take()
            pointer[].notified = False
            epoch = state[].epoch.load[ordering=Ordering.relaxed]()
            pointer[].epoch = epoch
        _ = self._owner
        _ = self._listener
        _ = self._ordinary_listener
        _ = pending^
        return epoch

    def detach(self):
        var state = self._owner._unsafe_mut_pointer()
        var pending: Optional[ReturnWaker] = None
        with BlockingScopedLock(state[].gate):
            var pointer = self._pointer()
            pointer[].active = False
            pointer[].notified = False
            if pointer[].target:
                pending = pointer[].target.take()
        _ = self._owner
        _ = self._listener
        _ = self._ordinary_listener
        _ = pending^

    def arm(
        self, wake: _RunWake, since_epoch: UInt64
    ) raises MemoryError -> Bool:
        """Install preheld readiness, waking immediately if notification raced.
        """
        var target: Optional[ReturnWaker] = wake.return_waker()
        var state = self._owner._unsafe_mut_pointer()
        var previous: Optional[ReturnWaker] = None
        var ready: Bool
        with BlockingScopedLock(state[].gate):
            var pointer = self._pointer()
            if pointer[].target:
                previous = pointer[].target.take()
            var current_epoch = state[].epoch.load[ordering=Ordering.relaxed]()
            ready = (
                pointer[].notified
                or since_epoch != current_epoch
                or current_epoch == UInt64.max
            )
            pointer[].active = True
            pointer[].epoch = current_epoch
            pointer[].notified = False
            if not ready:
                pointer[].target = target.take()
        _ = self._owner
        _ = self._listener
        _ = self._ordinary_listener
        if target:
            target.value().notify()
        _ = target^
        _ = previous^
        return ready
