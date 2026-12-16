"""Accepted empty cells transferred into a graph invocation before execution."""
from .storage import Reservation, UninitializedSlot, MemoryError
from ..core.capture import UnsafeAuditedCapture


struct _PreparedStepFrames(Movable, UnsafeAuditedCapture):
    var _first: Optional[UninitializedSlot]
    var _second: Optional[UninitializedSlot]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # Empty exclusive physical owners only.

    @inline(.always)
    def __init__(
        out self,
        var first: UninitializedSlot,
        var second: Optional[UninitializedSlot] = None,
    ):
        self._first = first^
        self._second = second^

    @inline(.always)
    def take[
        T: Movable & Deinitable
    ](mut self) raises MemoryError -> Optional[Reservation[T]]:
        if self._first and self._first.value().fits[T]():
            return self._first.take().into_reservation[T]()
        if self._second and self._second.value().fits[T]():
            return self._second.take().into_reservation[T]()
        return None
