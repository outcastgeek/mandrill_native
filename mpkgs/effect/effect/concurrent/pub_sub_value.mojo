"""Immutable broadcast ownership over native or preclaimed prepared payloads."""
from std.utils import Variant
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import SharedSlot, MemoryError
from ..memory.payload import PreparedPayloadView


struct PubSubValue[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Retain the actual payload generation without copying its value."""

    var _arm: Variant[SharedSlot[Self.T], PreparedPayloadView[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[Self.T]]()
        require_owned_capture[PreparedPayloadView[Self.T]]()

    def __init__(out self, var owner: SharedSlot[Self.T]):
        self._arm = Variant[SharedSlot[Self.T], PreparedPayloadView[Self.T]](
            owner^
        )

    def __init__(out self, var owner: PreparedPayloadView[Self.T]):
        self._arm = Variant[SharedSlot[Self.T], PreparedPayloadView[Self.T]](
            owner^
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[SharedSlot[Self.T]]():
            return Self(self._arm[SharedSlot[Self.T]].try_clone())
        return Self(self._arm[PreparedPayloadView[Self.T]].try_clone())

    def value(self) -> ref[self] Self.T:
        var address: Int
        if self._arm.isa[SharedSlot[Self.T]]():
            address = Int(Pointer(to=self._arm[SharedSlot[Self.T]].value()))
        else:
            address = Int(
                Pointer(to=self._arm[PreparedPayloadView[Self.T]].value())
            )
        # Both arms own the referenced value throughout this immutable borrow.
        return Pointer[Self.T, origin_of(self)](unsafe_from_address=address)[]
