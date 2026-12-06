"""Closed public lifecycle states and owning workflow checkpoints."""
from std.utils import Variant
from ..core.encoded import EncodedValue
from ..memory.storage import MemoryError
from .types import (
    EncodedWorkflowOutcome,
    WorkflowError,
    StoredWorkflowCheckpoint as _Checkpoint,
)


@fieldwise_init
struct _Ready(Movable):
    pass


@fieldwise_init
struct _Running(Movable):
    pass


@fieldwise_init
struct _Suspended(Movable):
    pass


@fieldwise_init
struct _Completed[B: EncodedValue](Movable):
    var outcome: EncodedWorkflowOutcome[Self.B]

    def take(deinit self) -> EncodedWorkflowOutcome[Self.B]:
        return self.outcome^


@fieldwise_init
struct _Cancelled(Movable):
    pass


@fieldwise_init
struct _Abandoned(Movable):
    pass


struct WorkflowStatus[B: EncodedValue](Equatable, Movable):
    comptime Arm = Variant[
        _Ready, _Running, _Suspended, _Completed[Self.B], _Cancelled, _Abandoned
    ]
    var _arm: Self.Arm

    def __init__(out self, *, var unsafe_arm: Self.Arm):
        self._arm = unsafe_arm^

    @staticmethod
    def ready() -> Self:
        return Self(unsafe_arm=_Ready())

    @staticmethod
    def running() -> Self:
        return Self(unsafe_arm=_Running())

    @staticmethod
    def suspended() -> Self:
        return Self(unsafe_arm=_Suspended())

    @staticmethod
    def completed(var outcome: EncodedWorkflowOutcome[Self.B]) -> Self:
        return Self(unsafe_arm=_Completed[Self.B](outcome^))

    @staticmethod
    def cancelled() -> Self:
        return Self(unsafe_arm=_Cancelled())

    @staticmethod
    def abandoned() -> Self:
        return Self(unsafe_arm=_Abandoned())

    def is_ready(self) -> Bool:
        return self._arm.isa[_Ready]()

    def is_running(self) -> Bool:
        return self._arm.isa[_Running]()

    def is_suspended(self) -> Bool:
        return self._arm.isa[_Suspended]()

    def is_completed(self) -> Bool:
        return self._arm.isa[_Completed[Self.B]]()

    def is_cancelled(self) -> Bool:
        return self._arm.isa[_Cancelled]()

    def is_abandoned(self) -> Bool:
        return self._arm.isa[_Abandoned]()

    def _raw_code(self) -> Int:
        if self.is_ready():
            return 0
        if self.is_running():
            return 1
        if self.is_suspended():
            return 2
        if self.is_completed():
            return 3
        if self.is_cancelled():
            return 4
        return 5

    def try_clone(self) raises MemoryError -> Self:
        if self.is_ready():
            return Self.ready()
        if self.is_running():
            return Self.running()
        if self.is_suspended():
            return Self.suspended()
        if self.is_completed():
            return Self.completed(
                self._arm[_Completed[Self.B]].outcome.try_clone()
            )
        if self.is_cancelled():
            return Self.cancelled()
        return Self.abandoned()

    def outcome(
        self,
    ) -> Optional[Pointer[EncodedWorkflowOutcome[Self.B], origin_of(self)]]:
        if not self.is_completed():
            return None
        # The checked variant arm and its payload remain borrowed from this status.
        return Pointer[EncodedWorkflowOutcome[Self.B], origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self._arm[_Completed[Self.B]].outcome)
            )
        )

    def into_outcome(deinit self) -> Optional[EncodedWorkflowOutcome[Self.B]]:
        if self.is_completed():
            return self._arm^.unwrap[_Completed[Self.B]]().take()
        return None

    def equals(self, other: Self) -> Bool:
        if self._raw_code() != other._raw_code():
            return False
        if self.is_completed():
            return self._arm[_Completed[Self.B]].outcome.equals(
                other._arm[_Completed[Self.B]].outcome
            )
        return True

    def __eq__(self, other: Self) -> Bool:
        return self.equals(other)

    @staticmethod
    def _from_raw(
        code: Int, var outcome: Optional[EncodedWorkflowOutcome[Self.B]]
    ) raises WorkflowError -> Self:
        if code == 3:
            if not outcome:
                raise WorkflowError(WorkflowError.InvalidTransition)
            return Self.completed(outcome.take())
        if outcome:
            raise WorkflowError(WorkflowError.InvalidTransition)
        if code == 0:
            return Self.ready()
        if code == 1:
            return Self.running()
        if code == 2:
            return Self.suspended()
        if code == 4:
            return Self.cancelled()
        if code == 5:
            return Self.abandoned()
        raise WorkflowError(WorkflowError.InvalidTransition)


@fieldwise_init
struct WorkflowCheckpoint[B: EncodedValue](Equatable, Movable):
    var status: WorkflowStatus[Self.B]
    var execution: UInt64

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.status.try_clone(), self.execution)

    def __eq__(self, other: Self) -> Bool:
        return self.execution == other.execution and self.status.equals(
            other.status
        )

    def _erase(self) -> _Checkpoint:
        return _Checkpoint(self.status._raw_code(), self.execution)

    def into_parts(deinit self) -> Tuple[WorkflowStatus[Self.B], UInt64]:
        var execution = self.execution
        return self.status^, execution

    def into_raw_parts(
        deinit self,
    ) -> Tuple[_Checkpoint, Optional[EncodedWorkflowOutcome[Self.B]]]:
        var raw = self._erase()
        var status, execution = self^.into_parts()
        return raw, status^.into_outcome()
