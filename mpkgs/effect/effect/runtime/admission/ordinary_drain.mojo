"""Ordinary shutdown ownership with separately admitted drain observation."""
from std.utils.lock import BlockingScopedLock
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import Outcome, Defect, LibraryDefect
from ...memory.storage import SharedSlot, MemoryError
from ..poll import PendingOperation, RunContext
from .state import _AdmissionState
from .drain import PreparedProviderDrain


struct ProviderDrainWait(PendingOperation, UnsafeAuditedCapture):
    """A registered drain wait, or an already observed terminal settlement."""

    comptime A = NoneType
    comptime E = Defect
    var _waiter: Optional[PreparedProviderDrain]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Optional[PreparedProviderDrain]]()

    def __init__(
        out self, *, var unsafe_waiter: Optional[PreparedProviderDrain]
    ):
        """Unsafe: None represents a previously observed drained provider."""
        self._waiter = unsafe_waiter^

    def poll_ready(mut self, mut context: RunContext) -> Bool:
        if self._waiter:
            return self._waiter.value().poll_ready(context)
        return True

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Defect]]:
        if self._waiter:
            return self._waiter.value().poll(context)
        return Outcome[NoneType, Defect].success(None)

    @inline(.always)
    def __await__(mut self) -> Optional[Outcome[NoneType, Defect]]:
        if self._waiter:
            return self._waiter.value().__await__()
        return Outcome[NoneType, Defect].success(None)

    def request_interrupt(mut self):
        # Settlement observation cannot cancel accepted provider drivers.
        pass

    def cancelled(self) -> Defect:
        return Defect.library(LibraryDefect.RunDriverDropped)

    def driver_lost(self) -> Defect:
        return Defect.library(LibraryDefect.RunDriverDropped)


struct ProviderDrain(Movable, UnsafeAuditedCapture):
    """Retain stopped admission without reserving a shutdown listener.

    Listener refusal affects only wait admission. The stopped provider and its
    independently owned accepted drivers remain responsible for settlement.
    """

    var _state: SharedSlot[_AdmissionState]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[_AdmissionState]]()

    def __init__(out self, *, var unsafe_state: SharedSlot[_AdmissionState]):
        """Unsafe: transfer a retained state after closing provider admission.
        """
        self._state = unsafe_state^

    def _settled(self) -> Bool:
        var state = self._state._unsafe_mut_pointer()
        var settled: Bool
        with BlockingScopedLock(state[].gate):
            settled = state[].closed and state[].drivers == 0
        _ = self._state
        return settled

    def wait(self) raises MemoryError -> ProviderDrainWait:
        """Admit native readiness only while accepted drivers remain live.

        A drained provider needs no listener, even with zero listener capacity.
        Failure leaves this drain retained and admission closed for a retry.
        """
        if self._settled():
            return ProviderDrainWait(unsafe_waiter=None)
        try:
            var owner = self._state.try_clone()
            var waiter = owner.value().drained.wait()
            return ProviderDrainWait(
                unsafe_waiter=PreparedProviderDrain(
                    unsafe_state=owner^, unsafe_waiter=waiter^
                )
            )
        except error:
            # Driver retirement can race the checked listener reservation.
            if self._settled():
                return ProviderDrainWait(unsafe_waiter=None)
            raise error^
