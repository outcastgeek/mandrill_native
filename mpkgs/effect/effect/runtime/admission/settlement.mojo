"""Selected-memory capacity settlement shared by a body and its driver."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError, PreparedMemory, SharedSlot
from .permits import PreparedCapacityPermit


struct _SettlementState(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var permit: Optional[PreparedCapacityPermit]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[BlockingSpinLock]()
        require_owned_capture[Optional[PreparedCapacityPermit]]()

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.permit = None


struct Settlement(Movable, UnsafeAuditedCapture):
    """Counted aliases share one capacity permit, separate from driver custody.
    """

    var _state: SharedSlot[_SettlementState]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[_SettlementState]]()

    def __init__(out self, *, var unsafe_state: SharedSlot[_SettlementState]):
        """Transfer a counted owner of an initialized settlement record."""
        self._state = unsafe_state^

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        """Reserve and initialize an empty shared record in selected memory."""
        return Self(
            unsafe_state=memory.reserve[_SettlementState]()
            .initialize(_SettlementState())
            .share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_state=self._state.try_clone())

    def set_permit(self, var permit: PreparedCapacityPermit) raises MemoryError:
        """Install capacity without replacing an already live permit."""
        var state = self._state._unsafe_mut_pointer()
        var occupied: Bool
        with BlockingScopedLock(state[].gate):
            occupied = Bool(state[].permit)
            if not occupied:
                state[].permit = permit^
        # Rejected input retires outside the settlement gate. In particular,
        # its admission-state destructor can never run under this lock.
        _ = self._state
        if occupied:
            raise MemoryError(MemoryError.Busy)

    def release(self):
        """Take shared capacity once, then retire it after unlocking."""
        var state = self._state._unsafe_mut_pointer()
        var retired: Optional[PreparedCapacityPermit] = None
        with BlockingScopedLock(state[].gate):
            if state[].permit:
                retired = state[].permit.take()
        _ = retired^
        _ = self._state
