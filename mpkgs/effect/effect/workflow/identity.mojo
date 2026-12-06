"""Workflow identity roles preserve the source StableKey encoding."""
from ..core.identity import StableIdentity, TextIdentity


struct _Run:
    pass


struct _Definition:
    pass


struct _Activity:
    pass


struct _Signal:
    pass


struct _Deadline:
    pass


struct _Compensation:
    pass


struct _Race:
    pass


comptime WorkflowRunId = StableIdentity[_Run]
comptime WorkflowDefinitionId = TextIdentity[_Definition]
comptime WorkflowActivityId = StableIdentity[_Activity]
comptime WorkflowSignalId = StableIdentity[_Signal]
comptime WorkflowDeadlineId = StableIdentity[_Deadline]
comptime WorkflowCompensationId = StableIdentity[_Compensation]
comptime WorkflowRaceId = StableIdentity[_Race]


from .types import WorkflowError


struct WorkflowVersion(ImplicitlyCopyable, Movable):
    """A checked nonzero UInt32 compatibility version."""

    var _value: UInt32

    def __init__(out self, value: UInt32) raises WorkflowError:
        if value == 0:
            raise WorkflowError(WorkflowError.InvalidIdentity)
        self._value = value

    def value(self) -> UInt32:
        return self._value
