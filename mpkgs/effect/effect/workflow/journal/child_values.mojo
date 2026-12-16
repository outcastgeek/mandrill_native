"""Child wait/status payloads independent of engine adapters."""
from std.utils import Variant
from ...core.encoded import EncodedValue
from ...memory.storage import MemoryError
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ..types import (
    EncodedWorkflowOutcome,
    StoredWorkflowStatus as WorkflowStatus,
)


@fieldwise_init
struct _Waiting(Movable):
    pass


@fieldwise_init
struct _Cancelled(Movable):
    pass


@fieldwise_init
struct _Abandoned(Movable):
    pass


struct ChildWait[Status: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _arm: Variant[_Waiting, Self.Status]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Status]()

    def __init__(out self, var arm: Variant[_Waiting, Self.Status]):
        self._arm = arm^

    @staticmethod
    def waiting() -> Self:
        return Self(Variant[_Waiting, Self.Status](_Waiting()))

    @staticmethod
    def terminal(var status: Self.Status) -> Self:
        return Self(Variant[_Waiting, Self.Status](status^))

    def is_waiting(self) -> Bool:
        return self._arm.isa[_Waiting]()

    def take_terminal(deinit self) -> Optional[Self.Status]:
        if self.is_waiting():
            return None
        return self._arm^.unwrap[Self.Status]()


struct ChildTerminal[B: EncodedValue](Movable, UnsafeAuditedCapture):
    var _arm: Variant[EncodedWorkflowOutcome[Self.B], _Cancelled, _Abandoned]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()

    def __init__(
        out self,
        var arm: Variant[
            EncodedWorkflowOutcome[Self.B], _Cancelled, _Abandoned
        ],
    ):
        self._arm = arm^

    @staticmethod
    def completed(var outcome: EncodedWorkflowOutcome[Self.B]) -> Self:
        return Self(
            Variant[EncodedWorkflowOutcome[Self.B], _Cancelled, _Abandoned](
                outcome^
            )
        )

    @staticmethod
    def cancelled() -> Self:
        return Self(
            Variant[EncodedWorkflowOutcome[Self.B], _Cancelled, _Abandoned](
                _Cancelled()
            )
        )

    @staticmethod
    def abandoned() -> Self:
        return Self(
            Variant[EncodedWorkflowOutcome[Self.B], _Cancelled, _Abandoned](
                _Abandoned()
            )
        )

    def status(self) -> Int:
        if self._arm.isa[_Cancelled]():
            return WorkflowStatus.Cancelled
        if self._arm.isa[_Abandoned]():
            return WorkflowStatus.Abandoned
        return WorkflowStatus.Completed

    def take_outcome(deinit self) -> Optional[EncodedWorkflowOutcome[Self.B]]:
        if self._arm.isa[EncodedWorkflowOutcome[Self.B]]():
            return self._arm^.unwrap[EncodedWorkflowOutcome[Self.B]]()
        return None

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[_Cancelled]():
            return Self.cancelled()
        if self._arm.isa[_Abandoned]():
            return Self.abandoned()
        return Self.completed(
            self._arm[EncodedWorkflowOutcome[Self.B]].try_clone()
        )
