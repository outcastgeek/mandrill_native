"""Startup-provisioned single-use channels with actual listener records.

State and listener inventories reuse SlotPool cells. Unique endpoints retain the
same physical channel until both retire. A pending receive can register its
Effect driver's readiness on the existing listener.
"""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from std.sys import size_of, align_of
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryError,
    PreparedMemory,
    Region,
    SlotPool,
    SharedSlot,
    PoolLease,
    _checked_add,
    MemoryPlan,
    Partition,
    RegionKey,
)
from ..core.outcome import Outcome, Defect, Refusal, LibraryDefect
from ..memory.admission import BoundedFailureReason
from ..runtime.poll import PendingOperation, RunContext
from ..runtime.wake import _RunWake, _schedule_resume
from std.builtin._coroutine import AnyCoroutine, _suspend_async


struct PreparedOneshotClosed(Equatable, ImplicitlyCopyable, Movable, Writable):
    """The unique sender retired without a delivered value."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True


struct _ReceiverListener(Movable):
    var registered: Bool
    var signals: Int
    var wake: Optional[_RunWake]
    var native: Optional[AnyCoroutine]

    def __init__(out self):
        self.registered = False
        self.signals = 0
        self.wake = None
        self.native = None


comptime _ListenerPointer = Pointer[_ReceiverListener, MutUnsafeUntrackedOrigin]


struct _State[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var lock: BlockingSpinLock
    var payload: Optional[Self.T]
    var sender_alive: Bool
    var receiver_alive: Bool
    var listener: Optional[_ListenerPointer]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning controls; recursively audit the retained payload T.
        """
        require_owned_capture[Self.T]()

    def __init__(out self):
        self.lock = BlockingSpinLock()
        self.payload = None
        self.sender_alive = False
        self.receiver_alive = False
        self.listener = None

    def take_notification(
        mut self,
    ) -> Tuple[Optional[_RunWake], Optional[AnyCoroutine]]:
        # Caller owns this publication gate. Receiver retirement removes this
        # pointer under the same gate before returning its listener cell.
        if case .some(listener) = self.listener:
            if listener[].registered:
                listener[].signals += Int(listener[].signals < Int.max)
                var native = listener[].native
                listener[].native = None
                if listener[].wake:
                    return listener[].wake.take(), native
                return None, native
        return None, None


def _new_state[
    T: Movable & Deinitable
](index: Int) raises MemoryError -> _State[T]:
    return _State[T]()


def _new_listener(index: Int) raises MemoryError -> _ReceiverListener:
    return _ReceiverListener()


struct _Inventory[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var states: SlotPool[_State[Self.T]]
    var listeners: SlotPool[_ReceiverListener]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning controls; recursively audit the retained payload T.
        """
        require_owned_capture[Self.T]()

    def __init__(
        out self,
        var states: SlotPool[_State[Self.T]],
        var listeners: SlotPool[_ReceiverListener],
    ):
        self.states = states^
        self.listeners = listeners^

    def __deinit__(deinit self):
        # Existing endpoint leases preserve their initialized cells after the
        # last pool handle retires; closing only removes further admission.
        self.states.close()
        self.listeners.close()


struct PreparedOneshotPool[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Finite startup inventory; try_channel performs no allocation or T copy.
    """

    var _unsafe_inventory: SharedSlot[_Inventory[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning controls; recursively audit the retained payload T.
        """
        require_owned_capture[Self.T]()

    def __init__(
        out self, *, var unsafe_inventory: SharedSlot[_Inventory[Self.T]]
    ):
        """Unsafe: transfer one fully initialized inventory owner of exact T."""
        self._unsafe_inventory = unsafe_inventory^

    @staticmethod
    def state_slot_bytes() -> Int:
        return size_of[_State[Self.T]]()

    @staticmethod
    def listener_slot_bytes() -> Int:
        return size_of[_ReceiverListener]()

    @staticmethod
    def control_slot_bytes() -> Int:
        return size_of[_Inventory[Self.T]]()

    @staticmethod
    def required_alignment() -> Int:
        return max(
            align_of[_State[Self.T]](),
            align_of[_ReceiverListener](),
            align_of[_Inventory[Self.T]](),
        )

    @staticmethod
    def storage_bytes(
        capacity: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        """Exact standalone root for equally sized state/listener fresh regions.

        Includes root control and three typed region headers/records/padding.
        The supplied regions' actual shapes remain authority when capacities or
        control sharing differ from this standalone layout.
        """
        if alignment < Self.required_alignment():
            raise MemoryError(
                MemoryError.UnsupportedAlignment,
                Self.required_alignment(),
                alignment,
            )
        var root = PreparedMemory.storage_bytes(0, 0, alignment)
        var states = PreparedMemory.storage_bytes(
            capacity, size_of[_State[Self.T]](), alignment
        )
        var listeners = PreparedMemory.storage_bytes(
            capacity, size_of[_ReceiverListener](), alignment
        )
        var controls = PreparedMemory.storage_bytes(
            1, size_of[_Inventory[Self.T]](), alignment
        )
        return _checked_add(
            _checked_add(root, states), _checked_add(listeners, controls)
        )

    @staticmethod
    def prepare(
        memory: PreparedMemory,
        capacity: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Self:
        """Prepare the complete inventory inside one allocation funded by R."""
        var plan = MemoryPlan(
            Self.storage_bytes(capacity, alignment),
            backing=memory,
            alignment=alignment,
        )
        var states = plan.partition(
            Partition[_OneshotStates](
                capacity, Self.state_slot_bytes(), alignment
            )
        )
        var listeners = plan.partition(
            Partition[_OneshotListeners](
                capacity, Self.listener_slot_bytes(), alignment
            )
        )
        var controls = plan.partition(
            Partition[_OneshotControls](1, Self.control_slot_bytes(), alignment)
        )
        var result = Self.prepare(
            states^, listeners^, controls.select(RegionKey[_OneshotControls]())
        )
        _ = plan^.seal()
        return result^

    @staticmethod
    def prepare[
        StateTag: AnyType, ListenerTag: AnyType
    ](
        var states: Region[StateTag],
        var listeners: Region[ListenerTag],
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        Self.audit_capture()
        # The inventory record is admitted before either preparation starts.
        var control = controls.reserve[_Inventory[Self.T]]()
        var state_pool = states^.prepare_pool[_State[Self.T]](
            _new_state[Self.T]
        )
        var listener_pool = listeners^.prepare_pool[_ReceiverListener](
            _new_listener
        )
        return Self(
            unsafe_inventory=control
            ^.initialize(
                _Inventory[Self.T](state_pool^, listener_pool^)
            ).share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_inventory=self._unsafe_inventory.try_clone())

    def active(self) -> Int:
        return self._unsafe_inventory.value().states.usage().active

    def active_listeners(self) -> Int:
        return self._unsafe_inventory.value().listeners.usage().active

    def try_channel(
        self,
    ) raises MemoryError -> Tuple[
        PreparedSender[Self.T], PreparedReceiver[Self.T]
    ]:
        var channel = self._unsafe_inventory.value().states.try_checkout()
        var listener = self._unsafe_inventory.value().listeners.try_checkout()
        # Checked retention precedes endpoint liveness publication. Failure
        # returns both the channel and its actual listener registration.
        var sender = channel^.share()
        var receiver = sender.try_clone()
        var pointer = sender._unsafe_mut_pointer()
        var notification = _ListenerPointer(
            unsafe_from_address=listener.address()
        )
        var open_marker = 0
        var open_key = Int(Pointer(to=open_marker)) | 1
        pointer[].lock.lock(open_key)
        var previous: Optional[Self.T] = None
        if pointer[].payload:
            previous = pointer[].payload.take()
        notification[].registered = True
        notification[].signals = 0
        notification[].native = None
        pointer[].listener = notification
        pointer[].sender_alive = True
        pointer[].receiver_alive = True
        _ = pointer[].lock.unlock(open_key)
        _ = previous^
        return (
            PreparedSender[Self.T](unsafe_state=sender^),
            PreparedReceiver[Self.T](
                unsafe_state=receiver^, unsafe_listener=listener^
            ),
        )


struct PreparedSender[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Unique send authority. send/send_if consume this endpoint exactly once.
    """

    var _unsafe_state: SharedSlot[_State[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning controls; recursively audit the retained payload T.
        """
        require_owned_capture[Self.T]()

    def __init__(out self, *, var unsafe_state: SharedSlot[_State[Self.T]]):
        """Unsafe: transfer the one sending authority of this live generation.
        """
        self._unsafe_state = unsafe_state^

    def __deinit__(deinit self):
        var state = self._unsafe_state._unsafe_mut_pointer()
        var close_marker = 0
        var close_key = Int(Pointer(to=close_marker)) | 1
        state[].lock.lock(close_key)
        var changed = state[].sender_alive
        state[].sender_alive = False
        var wake: Optional[_RunWake] = None
        var native: Optional[AnyCoroutine] = None
        if changed and state[].receiver_alive:
            wake, native = state[].take_notification()
        _ = state[].lock.unlock(close_key)
        if case .some(ref ready) = wake:
            ready.notify()
        if case .some(handle) = native:
            _schedule_resume(handle)
        _ = self._unsafe_state^

    def send(deinit self, var value: Self.T) -> Outcome[NoneType, Self.T]:
        def eligible(candidate: Self.T) -> Bool:
            return True

        return self^.send_if(value^, eligible)

    def send_if[
        F: def(Self.T) -> Bool
    ](deinit self, var value: Self.T, eligible: F) -> Outcome[NoneType, Self.T]:
        """Publish or return the original candidate without copying it.

        Eligibility runs only if reception is live and no value was published.
        Like Rust send_if, its nonraising predicate must not enter or retire this
        same channel while it owns the publication gate.
        """
        var state = self._unsafe_state._unsafe_mut_pointer()
        var send_marker = 0
        var send_key = Int(Pointer(to=send_marker)) | 1
        state[].lock.lock(send_key)
        var accepted = False
        if (
            state[].receiver_alive
            and state[].sender_alive
            and not state[].payload
        ):
            accepted = eligible(value)
        var result: Outcome[NoneType, Self.T]
        if accepted:
            state[].payload = value^
            result = Outcome[NoneType, Self.T].success(None)
        else:
            result = Outcome[NoneType, Self.T].failure(value^)
        state[].sender_alive = False
        var wake: Optional[_RunWake] = None
        var native: Optional[AnyCoroutine] = None
        if state[].receiver_alive:
            wake, native = state[].take_notification()
        _ = state[].lock.unlock(send_key)
        if case .some(ref ready) = wake:
            ready.notify()
        if case .some(handle) = native:
            _schedule_resume(handle)
        _ = self._unsafe_state^
        return result^


struct PreparedReceiver[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Unique receiver retaining its physical pre-admitted listener."""

    var _unsafe_state: SharedSlot[_State[Self.T]]
    var _unsafe_listener: PoolLease[_ReceiverListener]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning controls; recursively audit the retained payload T.
        """
        require_owned_capture[Self.T]()

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_State[Self.T]],
        var unsafe_listener: PoolLease[_ReceiverListener],
    ):
        """Unsafe: transfer the sole receiver and its registered listener owner.
        """
        self._unsafe_state = unsafe_state^
        self._unsafe_listener = unsafe_listener^

    def _close(self) -> Optional[Self.T]:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var listener = _ListenerPointer(
            unsafe_from_address=self._unsafe_listener.address()
        )
        var rx_marker = 0
        var rx_key = Int(Pointer(to=rx_marker)) | 1
        state[].lock.lock(rx_key)
        state[].receiver_alive = False
        state[].listener = None
        listener[].registered = False
        listener[].native = None
        var wake: Optional[_RunWake] = None
        if listener[].wake:
            wake = listener[].wake.take()
        var value: Optional[Self.T] = None
        if state[].payload:
            value = state[].payload.take()
        _ = state[].lock.unlock(rx_key)
        _ = wake^
        _ = self._unsafe_state
        _ = self._unsafe_listener
        return value^

    def __deinit__(deinit self):
        var abandoned = self._close()
        # Payload destruction runs outside the publication gate while the
        # endpoint still retains both state and listener storage.
        _ = abandoned^
        _ = self._unsafe_listener^
        _ = self._unsafe_state^

    def retire(deinit self) -> Optional[Self.T]:
        """Atomically retire reception and transfer anything already published.
        """
        var value = self._close()
        _ = self._unsafe_listener^
        _ = self._unsafe_state^
        return value^

    def notification_count(self) -> Int:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var listener = _ListenerPointer(
            unsafe_from_address=self._unsafe_listener.address()
        )
        var count_marker = 0
        var count_key = Int(Pointer(to=count_marker)) | 1
        state[].lock.lock(count_key)
        var signals = listener[].signals
        _ = state[].lock.unlock(count_key)
        _ = self._unsafe_state
        _ = self._unsafe_listener
        return signals

    def poll(mut self) -> Optional[Outcome[Self.T, PreparedOneshotClosed]]:
        """Observe readiness without consuming this endpoint."""
        var state = self._unsafe_state._unsafe_mut_pointer()
        var result: Optional[Outcome[Self.T, PreparedOneshotClosed]]
        with BlockingScopedLock(state[].lock):
            result = Self._poll_locked(state)
        _ = self._unsafe_state
        return result^

    def _register_native(mut self, handle: AnyCoroutine):
        var state = self._unsafe_state._unsafe_mut_pointer()
        var listener = _ListenerPointer(
            unsafe_from_address=self._unsafe_listener.address()
        )
        var ready: Bool
        with BlockingScopedLock(state[].lock):
            ready = Bool(state[].payload) or not state[].sender_alive
            if not ready:
                listener[].native = handle
        _ = self._unsafe_state
        _ = self._unsafe_listener
        if ready:
            _schedule_resume(handle)

    @inline(.always)
    def __await__(mut self) -> Outcome[Self.T, PreparedOneshotClosed]:
        """Borrow this unique endpoint until native delivery or sender closure.
        """
        var ready = self.poll()
        if ready:
            return ready.take()

        @inline(.always)
        def register(handle: AnyCoroutine) {mut self}:
            self._register_native(handle)

        _suspend_async(register)
        ready = self.poll()
        if ready:
            return ready.take()
        return Outcome[Self.T, PreparedOneshotClosed].failure(
            PreparedOneshotClosed()
        )

    def _poll_effect(
        mut self, mut context: RunContext
    ) raises MemoryError -> Optional[Outcome[Self.T, PreparedOneshotClosed]]:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var listener = _ListenerPointer(
            unsafe_from_address=self._unsafe_listener.address()
        )
        var result: Optional[Outcome[Self.T, PreparedOneshotClosed]]
        try:
            with BlockingScopedLock(state[].lock):
                if state[].sender_alive:
                    context._arm_wake(listener[].wake)
                result = Self._poll_locked(state)
        except error:
            _ = self._unsafe_state
            _ = self._unsafe_listener
            raise error^
        _ = self._unsafe_state
        _ = self._unsafe_listener
        return result^

    @staticmethod
    def _poll_locked(
        state: Pointer[_State[Self.T], MutUnsafeUntrackedOrigin]
    ) -> Optional[Outcome[Self.T, PreparedOneshotClosed]]:
        if state[].payload:
            return Outcome[Self.T, PreparedOneshotClosed].success(
                state[].payload.take()
            )
        if not state[].sender_alive:
            return Outcome[Self.T, PreparedOneshotClosed].failure(
                PreparedOneshotClosed()
            )
        return None

    def receive_operation(deinit self) -> ReceiveOperation[Self.T]:
        return ReceiveOperation[Self.T](self^)


struct ReceiveOperation[T: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    """Owned poll adapter; cancellation retires its actual receiver registration.
    """

    comptime A = Self.T
    comptime E = BoundedFailureReason[PreparedOneshotClosed, 0]
    var receiver: Optional[PreparedReceiver[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        """Reviewed owning controls; recursively audit the retained payload T.
        """
        require_owned_capture[Self.T]()

    var _unsafe_interrupted: Bool

    def __init__(out self, var receiver: PreparedReceiver[Self.T]):
        self.receiver = receiver^
        self._unsafe_interrupted = False

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self.receiver:
            return None
        if context.interrupted() or self._unsafe_interrupted:
            self.receiver = None
            return Outcome[Self.A, Self.E].failure(Self.E.interrupted())
        var ready: Optional[Outcome[Self.A, PreparedOneshotClosed]]
        try:
            ready = self.receiver.value()._poll_effect(context)
        except error:
            self.receiver = None
            return Outcome[Self.A, Self.E].failure(
                Self.E.refused(
                    Refusal(error.requested, error.available, 0, error.code)
                )
            )
        if not ready:
            return None
        self.receiver = None
        var delivered = ready.take()
        try:
            return Outcome[Self.A, Self.E].success(delivered^.take())
        except closed:
            return Outcome[Self.A, Self.E].failure(Self.E.expected(closed))

    def request_interrupt(mut self):
        self._unsafe_interrupted = True

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


struct _OneshotStates:
    pass


struct _OneshotListeners:
    pass


struct _OneshotControls:
    pass


def prepared_oneshot_storage_bytes[
    T: Movable & Deinitable
](alignment: Int = CACHE_LINE_ALIGNMENT) raises MemoryError -> Int:
    return PreparedOneshotPool[T].storage_bytes(1, alignment)


def prepared_oneshot[
    T: Movable & Deinitable
](
    memory: PreparedMemory, alignment: Int = CACHE_LINE_ALIGNMENT
) raises MemoryError -> Tuple[PreparedSender[T], PreparedReceiver[T]]:
    var pool = PreparedOneshotPool[T].prepare(memory, 1, alignment)
    return pool.try_channel()
