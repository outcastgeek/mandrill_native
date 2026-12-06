"""R-backed workflow journal records shared by provider operations."""
from std.utils.lock import BlockingSpinLock
from ...memory.storage import MemoryError
from ...core.encoded import EncodedValue as WorkflowStoredValue
from ..types import (
    StoredWorkflowHandle as WorkflowHandle,
    StoredWorkflowRegistration as WorkflowRegistration,
    StoredWorkflowHead as WorkflowHead,
    EncodedWorkflowOutcome,
    StoredRecordedActivity as RecordedActivity,
    StoredRecordedSignal as RecordedSignal,
    StoredRecordedChild as RecordedChild,
    StoredRecordedCompensation as RecordedCompensation,
    StoredRecordedRace as RecordedRace,
    StoredRecordedDeadline as RecordedDeadline,
    StoredWorkflowWait as WorkflowWait,
    StoredWorkflowWakeReason as WorkflowWakeReason,
)


struct _Run[K: WorkflowStoredValue, B: WorkflowStoredValue, history: Int](
    Movable
):
    var handle: WorkflowHandle[Self.K]
    var input: Self.B
    var compatibility: Self.B
    var status: Int
    var execution: UInt64
    var revision: UInt64
    var retained_bytes: Int
    var activities: Array[
        Optional[RecordedActivity[Self.K, Self.B]], Self.history
    ]
    var outcome: Optional[EncodedWorkflowOutcome[Self.B]]

    var signals: Array[Optional[RecordedSignal[Self.K, Self.B]], Self.history]
    var children: Array[Optional[RecordedChild[Self.K, Self.B]], Self.history]
    var compensations: Array[
        Optional[RecordedCompensation[Self.K, Self.B]], Self.history
    ]
    var races: Array[Optional[RecordedRace[Self.K]], Self.history]
    var waiting_on: Optional[WorkflowWait[Self.K]]
    var wake_reason: Optional[WorkflowWakeReason[Self.K]]
    var deadline: Optional[RecordedDeadline[Self.K]]

    def __init__(
        out self,
        var handle: WorkflowHandle[Self.K],
        var input: Self.B,
        var compatibility: Self.B,
        status: Int,
        execution: UInt64,
        revision: UInt64,
        retained_bytes: Int,
        var activities: Array[
            Optional[RecordedActivity[Self.K, Self.B]], Self.history
        ],
        var outcome: Optional[EncodedWorkflowOutcome[Self.B]],
    ):
        self.handle = handle^
        self.input = input^
        self.compatibility = compatibility^
        self.status = status
        self.execution = execution
        self.revision = revision
        self.retained_bytes = retained_bytes
        self.activities = activities^
        self.outcome = outcome^
        self.signals = Array[
            Optional[RecordedSignal[Self.K, Self.B]], Self.history
        ]()
        self.waiting_on = None
        self.children = Array[
            Optional[RecordedChild[Self.K, Self.B]], Self.history
        ]()
        self.compensations = Array[
            Optional[RecordedCompensation[Self.K, Self.B]], Self.history
        ]()
        self.races = Array[Optional[RecordedRace[Self.K]], Self.history]()
        self.wake_reason = None
        self.deadline = None

    def head(self) raises MemoryError -> WorkflowHead[Self.K, Self.B]:
        var outcome: Optional[EncodedWorkflowOutcome[Self.B]] = None
        if case .some(ref value) = self.outcome:
            outcome = value.try_clone()
        var waiting: Optional[WorkflowWait[Self.K]] = None
        if case .some(ref value) = self.waiting_on:
            waiting = value.try_clone()
        var wake: Optional[WorkflowWakeReason[Self.K]] = None
        if case .some(ref value) = self.wake_reason:
            wake = value.try_clone()
        var deadline: Optional[RecordedDeadline[Self.K]] = None
        if case .some(ref value) = self.deadline:
            deadline = value.try_clone()
        return WorkflowHead(
            self.handle.try_clone(),
            self.compatibility.try_clone(),
            self.input.try_clone(),
            outcome^,
            self.status,
            self.execution,
            self.revision,
            waiting^,
            wake^,
            deadline^,
        )


struct _State[
    K: WorkflowStoredValue,
    B: WorkflowStoredValue,
    definitions: Int,
    runs: Int,
    history: Int,
](Movable):
    var gate: BlockingSpinLock
    var definitions_table: Array[
        Optional[WorkflowRegistration[Self.K, Self.B]], Self.definitions
    ]
    var run_table: Array[
        Optional[_Run[Self.K, Self.B, Self.history]], Self.runs
    ]
    var identity_limit: Int
    var payload_limit: Int
    var run_limit: Int
    var closed: Bool

    def __init__(
        out self, identity_limit: Int, payload_limit: Int, run_limit: Int
    ):
        self.gate = BlockingSpinLock()
        self.definitions_table = Array[
            Optional[WorkflowRegistration[Self.K, Self.B]], Self.definitions
        ]()
        self.run_table = Array[
            Optional[_Run[Self.K, Self.B, Self.history]], Self.runs
        ]()
        self.identity_limit = identity_limit
        self.payload_limit = payload_limit
        self.run_limit = run_limit
        self.closed = False
