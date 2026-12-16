"""Prepared provider admission with distinct capacity and driver authorities."""
from std.sys import size_of
from std.utils.lock import BlockingScopedLock
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...concurrent.latch import PreparedLatch
from ...memory.storage import (
    MemoryError,
    MemoryPlan,
    PreparedMemory,
    Partition,
    Reservation,
    SharedSlot,
    _checked_add,
)
from .capacity import AdmissionCapacity
from .state import _AdmissionState
from .permits import (
    PreparedAdmissionPermit,
    PreparedCapacityPermit,
    PreparedDriverPermit,
)
from .errors import AdmissionError, PreparedAdmissionError
from .drain import PreparedProviderDrain


struct _AdmissionRegion:
    pass


struct _DrainRegion:
    pass


struct PreparedProviderAdmission(Movable, UnsafeAuditedCapture):
    """Share physically prepared controls without replenishing capacity.

    Accepted-work capacity and live driver ownership are separate counters.
    Stop closes new admission independently of drain-listener availability.
    """

    var _state: SharedSlot[_AdmissionState]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[_AdmissionState]]()

    def __init__(out self, *, var unsafe_state: SharedSlot[_AdmissionState]):
        """Unsafe: transfer controls with checked capacity and prepared latch.

        Counter obligations must match every live capacity/driver permit. New
        checked callers use prepare; try_clone retains this exact valid state.
        """
        self._state = unsafe_state^

    @staticmethod
    def storage_bytes(listeners: Int) raises MemoryError -> Int:
        """Actual state and latch-backing partition bytes, excluding plan root.
        """
        if listeners < 0:
            raise MemoryError(MemoryError.InvalidRange)
        return _checked_add(
            PreparedMemory.storage_bytes(1, size_of[_AdmissionState]()),
            PreparedMemory.storage_bytes(
                1, PreparedLatch.storage_bytes(listeners)
            ),
        )

    @staticmethod
    def nested_storage_bytes(listeners: Int) raises MemoryError -> Int:
        """Complete nested plan demand for prepare(PreparedMemory, ...)."""
        return _checked_add(
            PreparedMemory.storage_bytes(0, 0), Self.storage_bytes(listeners)
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan, maximum: Int, listeners: Int
    ) raises MemoryError -> Self:
        return Self._prepare(
            plan, AdmissionCapacity.bounded(maximum), listeners
        )

    @staticmethod
    def _initialize_reserved(
        var record: Reservation[_AdmissionState],
        var latch: PreparedLatch,
        capacity: AdmissionCapacity,
    ) -> Self:
        """Commit previously admitted state and notification storage."""
        var state = (
            record^.initialize(_AdmissionState(capacity, latch^)).share()
        )
        return Self(unsafe_state=state^)

    @staticmethod
    def _prepare(
        plan: MemoryPlan, capacity: AdmissionCapacity, listeners: Int
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(listeners)
        var controls = plan.partition(
            Partition[_AdmissionRegion](1, size_of[_AdmissionState]())
        )
        var drains = plan.partition(
            Partition[_DrainRegion](1, PreparedLatch.storage_bytes(listeners))
        )
        var latch = PreparedLatch.prepare(drains._memory, listeners)
        return Self._initialize_reserved(
            controls._memory.reserve[_AdmissionState](), latch^, capacity
        )

    @staticmethod
    def prepare(
        memory: PreparedMemory, maximum: Int, listeners: Int
    ) raises MemoryError -> Self:
        """Prepare the same controls using one allocation from selected R storage.
        """
        return Self._prepare(
            memory, AdmissionCapacity.bounded(maximum), listeners
        )

    @staticmethod
    def _prepare(
        memory: PreparedMemory, capacity: AdmissionCapacity, listeners: Int
    ) raises MemoryError -> Self:
        var plan = MemoryPlan(
            Self.nested_storage_bytes(listeners), backing=memory
        )
        var admission = Self._prepare(plan, capacity, listeners)
        _ = plan^.seal()
        return admission^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_state=self._state.try_clone())

    def _into_state(deinit self) -> SharedSlot[_AdmissionState]:
        return self._state^

    def reset_idle(mut self) raises MemoryError:
        """Reopen only after every permit, drain, and notifier owner retires."""
        if not self._state.is_unique():
            raise MemoryError(MemoryError.Busy)
        var state = self._state._unsafe_mut_pointer()
        var busy: Bool
        with BlockingScopedLock(state[].gate):
            busy = state[].active != 0 or state[].drivers != 0
        if busy:
            raise MemoryError(MemoryError.Busy)
        # Uniqueness excludes live notifier/observer aliases. Reset may acquire
        # latch metadata and retire its old completion outside our count gate.
        state[].drained.reset()
        with BlockingScopedLock(state[].gate):
            state[].closed = False
        _ = self._state

    def admit(self) raises PreparedAdmissionError -> PreparedAdmissionPermit:
        var capacity: SharedSlot[_AdmissionState]
        var driver: SharedSlot[_AdmissionState]
        try:
            capacity = self._state.try_clone()
            driver = self._state.try_clone()
        except error:
            raise PreparedAdmissionError.memory(error^)
        var state = self._state._unsafe_mut_pointer()
        var refusal: Optional[AdmissionError] = None
        with BlockingScopedLock(state[].gate):
            if state[].closed:
                refusal = AdmissionError.Closed
            elif state[].capacity.is_full(state[].active):
                refusal = AdmissionError.Full
            elif state[].active == Int.max or state[].drivers == Int.max:
                refusal = AdmissionError.Overflow
            else:
                state[].active += 1
                state[].drivers += 1
        # Both owners remain local through gate release on every refusal path.
        if refusal:
            raise PreparedAdmissionError.admission(refusal.take())
        _ = self._state
        return PreparedAdmissionPermit(
            PreparedCapacityPermit(unsafe_state=capacity^),
            PreparedDriverPermit(unsafe_state=driver^),
        )

    def is_open(self) -> Bool:
        var state = self._state._unsafe_mut_pointer()
        var opened: Bool
        with BlockingScopedLock(state[].gate):
            opened = not state[].closed
        _ = self._state
        return opened

    def active(self) -> Int:
        var state = self._state._unsafe_mut_pointer()
        var active: Int
        with BlockingScopedLock(state[].gate):
            active = state[].active
        _ = self._state
        return active

    def stop_now(self):
        var state = self._state._unsafe_mut_pointer()
        var wake: Bool
        with BlockingScopedLock(state[].gate):
            wake = not state[].closed and state[].drivers == 0
            state[].closed = True
        if wake:
            _ = state[].drained.open()
        _ = self._state

    def admit_drain(self) raises MemoryError -> PreparedProviderDrain:
        """Admit the listener before shutdown or work whose driver it observes.
        """
        var owner = self._state.try_clone()
        var waiter = self._state.value().drained.wait()
        return PreparedProviderDrain(unsafe_state=owner^, unsafe_waiter=waiter^)
