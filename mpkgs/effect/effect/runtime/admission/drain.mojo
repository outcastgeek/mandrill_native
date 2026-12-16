"""Admitted readiness for closed providers after their accepted drivers retire."""
from std.utils.lock import BlockingScopedLock
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import Outcome, Defect, LibraryDefect
from ...concurrent.latch import PreparedLatchWait
from ...memory.storage import SharedSlot
from ..poll import PendingOperation, RunContext
from .state import _AdmissionState


struct PreparedProviderDrain(PendingOperation, UnsafeAuditedCapture):
    """Observe driver settlement independently from reusable capacity permits.
    """

    comptime A = NoneType
    comptime E = Defect
    var _state: SharedSlot[_AdmissionState]
    var _waiter: PreparedLatchWait

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[_AdmissionState]]()
        require_owned_capture[PreparedLatchWait]()

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[_AdmissionState],
        var unsafe_waiter: PreparedLatchWait,
    ):
        """Unsafe: transfer the waiter registered on this exact state's latch.

        Both owners must be acquired before starting accepted work. Retain this
        observer until actual driver retirement; interruption cannot cancel it.
        """
        self._state = unsafe_state^
        self._waiter = unsafe_waiter^

    def __deinit__(deinit self):
        # Unregister native readiness while the provider's state is still owned.
        _ = self._waiter^
        _ = self._state^

    def _settled(self) -> Bool:
        var state = self._state._unsafe_mut_pointer()
        var settled: Bool
        with BlockingScopedLock(state[].gate):
            settled = state[].closed and state[].drivers == 0
        _ = self._state
        return settled

    def poll_ready(mut self, mut context: RunContext) -> Bool:
        """Explicitly poll settlement without arming the Effect driver's wake.

        Native service drivers may use their existing cooperative resumption;
        poll(context) and native await provide registered readiness instead.
        """
        # The admitted latch listener precedes this final counter observation.
        # DeferredWait.poll otherwise cancels its registration on interruption.
        var depth = context.mask_depth
        context.mask_depth = max(1, depth)
        var ready = self._waiter.poll(context)
        context.mask_depth = depth
        _ = ready^
        return self._settled()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Defect]]:
        """Arm Effect readiness; a retain refusal fails only this observation.

        An observation failure does not assert that accepted drivers retired.
        Their separate permit owners remain responsible for actual settlement.
        """
        var depth = context.mask_depth
        context.mask_depth = max(1, depth)
        try:
            var ready = self._waiter._poll_effect(context)
            _ = ready^
        except error:
            context.mask_depth = depth
            return Outcome[NoneType, Defect].failure(Defect.from_memory(error))
        context.mask_depth = depth
        if self._settled():
            return Outcome[NoneType, Defect].success(None)
        return None

    @inline(.always)
    def __await__(mut self) -> Optional[Outcome[NoneType, Defect]]:
        """Suspend on the existing admitted native listener until driver drain.
        """
        var ready = self._waiter.__await__()
        _ = ready^
        if self._settled():
            return Outcome[NoneType, Defect].success(None)
        return None

    def request_interrupt(mut self):
        # Cancelling this observer must never publish driver retirement early.
        pass

    def cancelled(self) -> Defect:
        return Defect.library(LibraryDefect.RunDriverDropped)

    def driver_lost(self) -> Defect:
        return Defect.library(LibraryDefect.RunDriverDropped)
