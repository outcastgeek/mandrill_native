"""Affine accepted-capacity and driver authorities for prepared admission."""
from std.utils.lock import BlockingScopedLock
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import SharedSlot
from .state import _AdmissionState


struct PreparedCapacityPermit(Movable, UnsafeAuditedCapture):
    """Own one accepted operation's capacity until its actual settlement."""

    var _state: Optional[SharedSlot[_AdmissionState]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Optional[SharedSlot[_AdmissionState]]]()

    def __init__(
        out self, *, var unsafe_state: Optional[SharedSlot[_AdmissionState]]
    ):
        """Unsafe: transfer the existing owner of one committed active count.

        A present owner must already represent exactly one accepted capacity
        unit. No counter is incremented here and that obligation cannot alias.
        Checked admission acquires its owner before committing the count.
        """
        self._state = unsafe_state^

    def retire(mut self):
        """Release capacity once, independently of driver ownership and drain.
        """
        if self._state:
            var owner = self._state.take()
            # SAFETY: this permit retains its admitted state throughout access;
            # metadata mutation is serialized and retirement clears custody first.
            var state = owner._unsafe_mut_pointer()
            with BlockingScopedLock(state[].gate):
                state[].active -= 1
            _ = owner^

    def __deinit__(deinit self):
        self.retire()


struct PreparedDriverPermit(Movable, UnsafeAuditedCapture):
    """Own one live driver wrapper; retirement can complete a closed drain."""

    var _state: Optional[SharedSlot[_AdmissionState]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Optional[SharedSlot[_AdmissionState]]]()

    def __init__(
        out self, *, var unsafe_state: Optional[SharedSlot[_AdmissionState]]
    ):
        """Unsafe: transfer the existing owner of one committed driver count.

        A present owner must represent exactly one live driver wrapper. It is
        independent of capacity retirement and must not be duplicated.
        """
        self._state = unsafe_state^

    def retire(mut self):
        """Release one driver and publish closed-drain readiness outside the gate.
        """
        if self._state:
            var owner = self._state.take()
            # SAFETY: the local owner retains this exact state through metadata
            # access and any reentrant observer scheduled by drained.open().
            var state = owner._unsafe_mut_pointer()
            var wake: Bool
            with BlockingScopedLock(state[].gate):
                state[].drivers -= 1
                wake = state[].closed and state[].drivers == 0
            if wake:
                _ = state[].drained.open()
            _ = owner^

    def __deinit__(deinit self):
        self.retire()


struct PreparedAdmissionPermit(Movable, UnsafeAuditedCapture):
    """The already admitted capacity and driver authorities, separable once."""

    var capacity: PreparedCapacityPermit
    var driver: PreparedDriverPermit

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedCapacityPermit]()
        require_owned_capture[PreparedDriverPermit]()

    def __init__(
        out self,
        var capacity: PreparedCapacityPermit,
        var driver: PreparedDriverPermit,
    ):
        """Combine existing affine permits without manufacturing admission."""
        self.capacity = capacity^
        self.driver = driver^

    def split(
        deinit self,
    ) -> Tuple[PreparedCapacityPermit, PreparedDriverPermit]:
        """Transfer each authority to the owner responsible for its retirement.
        """
        return self.capacity^, self.driver^
