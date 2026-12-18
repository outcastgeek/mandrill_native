"""A coalescing readiness notification for one Effect driver."""

from std.atomic import Atomic, Ordering
from std.builtin._coroutine import AnyCoroutine, _suspend_async
from std.runtime._asyncrt import _async_execute
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotLease,
    ReturnWaker,
)
from ..core.capture import UnsafeAuditedCapture


def _schedule_resume(handle: AnyCoroutine):
    """Return native execution to the upstream queue instead of resuming inline.
    """
    _async_execute[NoneType](handle, desired_worker_id=-1)


comptime _WAKE_READY: Int64 = 1
comptime _WAKE_CANCELLED: Int64 = 2
comptime _WAKE_CLOSED: Int64 = 4


struct _WakeCell(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var _state: Atomic[Int64]
    var waiter: Optional[AnyCoroutine]
    var external_waker: Optional[ReturnWaker]
    var forward: Optional[Pointer[_ForwardWake, MutUnsafeUntrackedOrigin]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Closed native readiness metadata, same proof as _RunWake: the await
        # borrow keeps a coroutine frame live, external_waker owns a checked
        # ReturnWaker, and intrusive forwarding links unlink under this gate.
        pass

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self._state = Atomic[Int64](0)
        self.waiter = None
        self.external_waker = None
        self.forward = None


@fieldwise_init
struct _RunWake(Movable, UnsafeAuditedCapture):
    var _owner: SharedSlot[_WakeCell]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Owning metadata only. Every intrusive link is retained by a
        # registration that unlinks under this same cell's gate before drop.
        pass

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(memory._reserve_shared[_WakeCell](_WakeCell()))

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    @inline(.always)
    def same_channel(self, other: Self) -> Bool:
        return (
            self._owner._unsafe_mut_pointer()
            == other._owner._unsafe_mut_pointer()
        )

    def _signal(self, cancel: Bool) -> Bool:
        var changed, waiter, external = _publish_signal(
            self._owner._unsafe_mut_pointer(), cancel
        )
        # Finish every access to the producer before native execution resumes.
        _ = self._owner
        if cancel and changed:
            self._notify_forwarders()
        if case .some(handle) = waiter:
            _schedule_resume(handle)
        if case .some(ref target) = external:
            target.notify()
        _ = external^
        return changed

    def return_waker(self) raises MemoryError -> ReturnWaker:
        """Checked alias of this readiness cell; no new cell or native allocation.
        """
        return ReturnWaker.from_shared[_WakeCell, _notify_return_cell](
            self._owner.try_clone()
        )

    def _notify_forwarders(self):
        # Request/closure status is published before scheduling any driver.
        # Each detach transfers its preheld target owner; there is
        # no allocation or fallible retain while notification is in progress.
        var cell = self._owner._unsafe_mut_pointer()
        while True:
            var target: Optional[Self]
            with BlockingScopedLock(cell[].gate):
                if not cell[].forward:
                    break
                target = _detach_forward(cell, cell[].forward.value())
            if case .some(ref selected) = target:
                selected.notify()
        _ = self._owner

    def forward_to(
        self, target: Self, memory: PreparedMemory
    ) raises MemoryError -> Optional[_WakeForwardRegistration]:
        """Forward request/closure readiness to an independent driver channel.
        """
        if self.same_channel(target):
            return None
        var source = self.try_clone()
        var retained = target.try_clone()
        var record = memory.reserve[_ForwardWake]().initialize(
            _ForwardWake(retained^)
        )
        var cell = self._owner._unsafe_mut_pointer()
        var pointer = Pointer[_ForwardWake, MutUnsafeUntrackedOrigin](
            unsafe_from_address=record.address()
        )
        var already_ready: Bool
        with BlockingScopedLock(cell[].gate):
            already_ready = (
                cell[]._state.load[ordering=Ordering.relaxed]()
                & (_WAKE_CANCELLED | _WAKE_CLOSED)
            ) != 0
            if not already_ready:
                pointer[].next = cell[].forward
                if case .some(next) = cell[].forward:
                    next[].previous = pointer
                pointer[].linked = True
                cell[].forward = pointer
        _ = self._owner
        if already_ready:
            var pending_target: Optional[
                _RunWake
            ] = record.value().target.take()
            if pending_target:
                pending_target.value().notify()
        return _WakeForwardRegistration(source^, record^)

    def notify(self):
        _ = self._signal(False)

    def request_cancel(self) -> Bool:
        return self._signal(True)

    @inline(.always)
    def cancellation_requested(self) -> Bool:
        var cell = self._owner._unsafe_mut_pointer()
        var requested = (
            cell[]._state.load[ordering=Ordering.acquire]() & _WAKE_CANCELLED
        ) != 0
        _ = self._owner
        return requested

    @inline(.always)
    def is_closed(self) -> Bool:
        var cell = self._owner._unsafe_mut_pointer()
        var closed = (
            cell[]._state.load[ordering=Ordering.acquire]() & _WAKE_CLOSED
        ) != 0
        _ = self._owner
        return closed

    def close(self):
        var cell = self._owner._unsafe_mut_pointer()
        var waiter: Optional[AnyCoroutine]
        var external: Optional[ReturnWaker] = None
        with BlockingScopedLock(cell[].gate):
            var state = cell[]._state.load[ordering=Ordering.relaxed]()
            cell[]._state.store[ordering=Ordering.release](state | _WAKE_CLOSED)
            waiter = cell[].waiter
            cell[].waiter = None
            if cell[].external_waker:
                external = cell[].external_waker.take()
        _ = self._owner
        # Closure is readiness, not a cancellation request. Notify targets so
        # their owners can inspect this source's terminal status independently.
        self._notify_forwarders()
        if case .some(handle) = waiter:
            _schedule_resume(handle)
        if case .some(ref target) = external:
            target.notify()
        _ = external^

    def register_waker(self, var waker: ReturnWaker):
        """Register an external ReturnWaker without allocating or holding locks across notify.
        """
        var cell = self._owner._unsafe_mut_pointer()
        var fire: Optional[ReturnWaker] = None
        var previous: Optional[ReturnWaker] = None
        with BlockingScopedLock(cell[].gate):
            var state = cell[]._state.load[ordering=Ordering.relaxed]()
            var ready = (state & (_WAKE_READY | _WAKE_CLOSED)) != 0
            if ready:
                if (state & _WAKE_READY) != 0:
                    cell[]._state.store[ordering=Ordering.release](
                        state ^ _WAKE_READY
                    )
                fire = waker^
            else:
                if cell[].external_waker:
                    previous = cell[].external_waker.take()
                cell[].external_waker = waker^
        _ = self._owner
        _ = previous^
        if case .some(ref target) = fire:
            target.notify()
        _ = fire^

    def _take_ready(self) -> Bool:
        var cell = self._owner._unsafe_mut_pointer()
        var snapshot = cell[]._state.load[ordering=Ordering.acquire]()
        if (snapshot & (_WAKE_READY | _WAKE_CLOSED)) == 0:
            _ = self._owner
            return False
        if (snapshot & _WAKE_CLOSED) != 0 and (snapshot & _WAKE_READY) == 0:
            _ = self._owner
            return True
        var ready: Bool
        with BlockingScopedLock(cell[].gate):
            var state = cell[]._state.load[ordering=Ordering.relaxed]()
            ready = (state & (_WAKE_READY | _WAKE_CLOSED)) != 0
            if (state & _WAKE_READY) != 0:
                cell[]._state.store[ordering=Ordering.release](
                    state ^ _WAKE_READY
                )
        _ = self._owner
        return ready

    @inline(.always)
    def _register(self, handle: AnyCoroutine):
        var cell = self._owner._unsafe_mut_pointer()
        var ready: Bool
        with BlockingScopedLock(cell[].gate):
            var state = cell[]._state.load[ordering=Ordering.relaxed]()
            ready = (state & (_WAKE_READY | _WAKE_CLOSED)) != 0
            if ready:
                if (state & _WAKE_READY) != 0:
                    cell[]._state.store[ordering=Ordering.release](
                        state ^ _WAKE_READY
                    )
            else:
                cell[].waiter = handle
        _ = self._owner
        if ready:
            _schedule_resume(handle)

    @inline(.always)
    def __await__(mut self) -> Bool:
        if self._take_ready():
            return True

        @inline(.always)
        def register(handle: AnyCoroutine) {self}:
            self._register(handle)

        _suspend_async(register)
        return True


def _publish_signal(
    cell: Pointer[_WakeCell, MutUnsafeUntrackedOrigin], cancel: Bool
) -> Tuple[Bool, Optional[AnyCoroutine], Optional[ReturnWaker]]:
    var waiter: Optional[AnyCoroutine] = None
    var external: Optional[ReturnWaker] = None
    var changed = False
    with BlockingScopedLock(cell[].gate):
        var state = cell[]._state.load[ordering=Ordering.relaxed]()
        var is_closed = (state & _WAKE_CLOSED) != 0
        var is_cancelled = (state & _WAKE_CANCELLED) != 0
        if not is_closed and not (cancel and is_cancelled):
            changed = True
            var next_state = state | _WAKE_READY
            if cancel:
                next_state |= _WAKE_CANCELLED
            waiter = cell[].waiter
            cell[].waiter = None
            if cell[].external_waker:
                external = cell[].external_waker.take()
            if waiter or external:
                next_state = next_state ^ _WAKE_READY
            cell[]._state.store[ordering=Ordering.release](next_state)
    return (changed, waiter, external^)


def _notify_return_cell(cell: _WakeCell):
    # The constructor-paired ReturnWaker retains this exact cell through the
    # callback. Mutation is interior metadata synchronization under its gate.
    var pointer = Pointer[_WakeCell, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=cell))
    )
    var _, waiter, external = _publish_signal(pointer, False)
    if case .some(handle) = waiter:
        _schedule_resume(handle)
    if case .some(ref target) = external:
        target.notify()
    _ = external^


struct _ForwardWake(Movable):
    var previous: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var next: Optional[Pointer[Self, MutUnsafeUntrackedOrigin]]
    var linked: Bool
    var target: Optional[_RunWake]

    def __init__(out self, var target: _RunWake):
        self.previous = None
        self.next = None
        self.linked = False
        self.target = target^


def _detach_forward(
    cell: Pointer[_WakeCell, MutUnsafeUntrackedOrigin],
    record: Pointer[_ForwardWake, MutUnsafeUntrackedOrigin],
) -> Optional[_RunWake]:
    # Caller holds the source gate. The registration owns the record until
    # unlink completes; no pointer to it is used after the gate is released.
    if not record[].linked:
        return None
    if case .some(previous) = record[].previous:
        previous[].next = record[].next
    else:
        cell[].forward = record[].next
    if case .some(next) = record[].next:
        next[].previous = record[].previous
    record[].previous = None
    record[].next = None
    record[].linked = False
    if record[].target:
        return record[].target.take()
    return None


@fieldwise_init
struct _WakeForwardRegistration(Movable, UnsafeAuditedCapture):
    var source: _RunWake
    var record: SlotLease[_ForwardWake]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Constructor-paired owned registration. Its only raw pointers are
        # metadata links synchronized by the retained source's gate.
        pass

    def __deinit__(deinit self):
        var cell = self.source._owner._unsafe_mut_pointer()
        var pointer = Pointer[_ForwardWake, MutUnsafeUntrackedOrigin](
            unsafe_from_address=self.record.address()
        )
        var target: Optional[_RunWake]
        with BlockingScopedLock(cell[].gate):
            target = _detach_forward(cell, pointer)
        _ = target^
        _ = self.record^
        _ = self.source^
