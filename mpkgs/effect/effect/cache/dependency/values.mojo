"""Shared immutable loaded payload and owned dependency identities."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import SharedSlot, MemoryError
from ...memory.buffer import PreparedValues
from ..shared import SharedValue


@fieldwise_init
struct DependencyValue[A: Movable & Deinitable, D: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var value: SharedValue[Self.A]
    var dependencies: SharedSlot[PreparedValues[Self.D]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.D]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.value.try_clone(), self.dependencies.try_clone())
