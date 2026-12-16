"""R-owned FIFO diagnostics with explicit capacity and overflow policy."""
from std.utils.lock import BlockingSpinLock
from ._telemetry_sync import OwnerLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Defect
from ..memory.storage import PreparedMemory, SharedSlot, MemoryError
from ..memory.buffer import PreparedValues


@fieldwise_init
struct DiagnosticCapacity(ImplicitlyCopyable):
    var limit: Int

    @staticmethod
    def unbounded() -> Self:
        return Self(-1)

    @staticmethod
    def bounded(limit: Int) raises MemoryError -> Self:
        if limit <= 0:
            raise MemoryError(MemoryError.InvalidLayout)
        return Self(limit)


@fieldwise_init
struct DiagnosticOverflow(Equatable, ImplicitlyCopyable):
    var code: Int
    comptime discard_oldest = Self(0)
    comptime discard_newest = Self(1)

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code


struct _State(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var entries: PreparedValues[Defect]
    var discarded: UInt
    var capacity: DiagnosticCapacity
    var overflow: DiagnosticOverflow
    var storage: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Fixed stock gate and scalar policies; every queued defect owns its cause.
        require_owned_capture[Defect]()
        require_owned_capture[PreparedMemory]()

    def __init__(
        out self,
        capacity: DiagnosticCapacity,
        overflow: DiagnosticOverflow,
        var storage: PreparedMemory,
    ):
        self.gate = BlockingSpinLock()
        self.entries = PreparedValues[Defect]()
        self.discarded = 0
        self.capacity = capacity
        self.overflow = overflow
        self.storage = storage^

    def discard(mut self):
        if self.discarded < UInt.max:
            self.discarded += 1

    def take_entries(mut self) -> PreparedValues[Defect]:
        var entries = self.entries^
        self.entries = PreparedValues[Defect]()
        return entries^


struct Diagnostics(Movable):
    var _state: SharedSlot[_State]

    def __init__(
        out self,
        capacity: DiagnosticCapacity,
        overflow: DiagnosticOverflow,
        controls: PreparedMemory,
        storage: PreparedMemory,
    ) raises MemoryError:
        self._state = (
            controls.reserve[_State]()
            .initialize(_State(capacity, overflow, storage.try_clone()))
            .share()
        )

    def __init__(out self, *, var unsafe_state: SharedSlot[_State]):
        self._state = unsafe_state^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_state=self._state.try_clone())

    def record(self, var defect: Defect):
        var incoming: Optional[Defect] = defect^
        var retired: Optional[Defect] = None
        var pointer = self._state._unsafe_mut_pointer()
        ref state = pointer[]
        var lock = OwnerLock(Pointer(to=self._state), Pointer(to=state.gate))
        with lock:
            var accept = True
            if (
                state.capacity.limit >= 0
                and len(state.entries) >= state.capacity.limit
            ):
                state.discard()
                if state.overflow == .discard_newest:
                    accept = False
                else:
                    retired = state.entries.pop_front()
            if accept and len(state.entries) == state.entries.capacity():
                try:
                    var current = state.entries.capacity()
                    if current == Int.max:
                        raise MemoryError(MemoryError.ArithmeticOverflow)
                    var required = current + 1
                    var capacity = (
                        max(required, current * 2) if current
                        <= Int.max // 2 else required
                    )
                    if (
                        state.capacity.limit >= 0
                        and capacity > state.capacity.limit
                    ):
                        capacity = state.capacity.limit
                    try:
                        state.entries.reserve_capacity(state.storage, capacity)
                    except error:
                        if capacity > required:
                            state.entries.reserve_capacity(
                                state.storage, required
                            )
                        else:
                            raise error^
                except:
                    state.discard()
                    accept = False
            if accept:
                state.entries._unsafe_append_reserved(incoming.take())
        _ = retired^
        _ = incoming^

    def drain(self) -> PreparedValues[Defect]:
        var pointer = self._state._unsafe_mut_pointer()
        ref state = pointer[]
        var lock = OwnerLock(Pointer(to=self._state), Pointer(to=state.gate))
        with lock:
            return state.take_entries()

    def discarded(self) -> UInt:
        var pointer = self._state._unsafe_mut_pointer()
        var lock = OwnerLock(
            Pointer(to=self._state), Pointer(to=pointer[].gate)
        )
        with lock:
            return pointer[].discarded
