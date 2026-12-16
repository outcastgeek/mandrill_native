"""Selected-R workflow inventory with ordinary growth or independent prepared loans."""
from std.utils.lock import BlockingSpinLock
from ...cache.index import CacheList
from ...core.encoded import EncodedValue
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, MemoryError, _checked_add
from .capacity import PreparedWorkflowCapacity
from .prepared_storage import PreparedWorkflowStorage, PreparedWorkflowHistories
from ..types import (
    StoredWorkflowRegistration as WorkflowRegistration,
    StoredWorkflowHandle as WorkflowHandle,
    StoredWorkflowHead as WorkflowHead,
    StoredWorkflowStatus as WorkflowStatus,
    EncodedWorkflowOutcome,
    StoredRecordedActivity as RecordedActivity,
    StoredRecordedChild as RecordedChild,
    StoredRecordedSignal as RecordedSignal,
    StoredRecordedCompensation as RecordedCompensation,
    StoredRecordedRace as RecordedRace,
    StoredRecordedDeadline as RecordedDeadline,
    StoredWorkflowWait as WorkflowWait,
    StoredWorkflowWakeReason as WorkflowWakeReason,
)


struct _Run[K: EncodedValue, B: EncodedValue](Movable):
    var handle: WorkflowHandle[Self.K]
    var input: Self.B
    var compatibility: Self.B
    var status: Int
    var execution: UInt64
    var revision: UInt64
    var retained_bytes: Int
    var activities: CacheList[RecordedActivity[Self.K, Self.B]]
    var children: CacheList[RecordedChild[Self.K, Self.B]]
    var signals: CacheList[RecordedSignal[Self.K, Self.B]]
    var compensations: CacheList[RecordedCompensation[Self.K, Self.B]]
    var races: CacheList[RecordedRace[Self.K]]
    var outcome: Optional[EncodedWorkflowOutcome[Self.B]]
    var deadline: Optional[RecordedDeadline[Self.K]]
    var waiting_on: Optional[WorkflowWait[Self.K]]
    var wake_reason: Optional[WorkflowWakeReason[Self.K]]

    def __init__(
        out self,
        var handle: WorkflowHandle[Self.K],
        var input: Self.B,
        var compatibility: Self.B,
        memory: PreparedMemory,
    ) raises MemoryError:
        self.handle = handle^
        self.input = input^
        self.compatibility = compatibility^
        self.status = WorkflowStatus.Ready
        self.execution = 0
        self.revision = 0
        self.retained_bytes = 0
        self.activities = CacheList[RecordedActivity[Self.K, Self.B]](memory)
        self.children = CacheList[RecordedChild[Self.K, Self.B]](memory)
        self.signals = CacheList[RecordedSignal[Self.K, Self.B]](memory)
        self.compensations = CacheList[RecordedCompensation[Self.K, Self.B]](
            memory
        )
        self.races = CacheList[RecordedRace[Self.K]](memory)
        self.outcome = None
        self.deadline = None
        self.waiting_on = None
        self.wake_reason = None

    def __init__(
        out self,
        var handle: WorkflowHandle[Self.K],
        var input: Self.B,
        var compatibility: Self.B,
        var histories: PreparedWorkflowHistories[Self.K, Self.B],
        retained_bytes: Int,
    ):
        self.handle = handle^
        self.input = input^
        self.compatibility = compatibility^
        self.status = WorkflowStatus.Ready
        self.execution = 0
        self.revision = 0
        self.retained_bytes = retained_bytes
        var activities, children, signals, compensations, races = (
            histories^.into_parts()
        )
        self.activities = activities^
        self.children = children^
        self.signals = signals^
        self.compensations = compensations^
        self.races = races^
        self.outcome = None
        self.deadline = None
        self.waiting_on = None
        self.wake_reason = None

    def prepare_history(
        self,
        capacity: Optional[PreparedWorkflowCapacity],
        identity1: Int = -1,
        identity2: Int = -1,
        payload1: Int = -1,
        payload2: Int = -1,
    ) raises MemoryError -> Tuple[Int, UInt64]:
        if not capacity:
            return self.retained_bytes, self.revision
        check_identity(capacity, identity1)
        check_identity(capacity, identity2)
        var bytes = payload_bytes(
            capacity, self.retained_bytes, payload1, payload2
        )
        if self.revision == UInt64.max:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        return bytes, self.revision + 1

    def publish_history(mut self, charge: Tuple[Int, UInt64]):
        self.retained_bytes = charge[0]
        self.revision = charge[1]

    def head(self) raises MemoryError -> WorkflowHead[Self.K, Self.B]:
        var outcome: Optional[EncodedWorkflowOutcome[Self.B]] = None
        var deadline: Optional[RecordedDeadline[Self.K]] = None
        var waiting: Optional[WorkflowWait[Self.K]] = None
        var wake: Optional[WorkflowWakeReason[Self.K]] = None
        if self.outcome:
            outcome = self.outcome.value().try_clone()
        if self.deadline:
            deadline = self.deadline.value().try_clone()
        if self.waiting_on:
            waiting = self.waiting_on.value().try_clone()
        if self.wake_reason:
            wake = self.wake_reason.value().try_clone()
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


struct _State[K: EncodedValue, B: EncodedValue](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var definitions: CacheList[WorkflowRegistration[Self.K, Self.B]]
    var runs: CacheList[_Run[Self.K, Self.B]]
    var memory: PreparedMemory
    var closed: Bool
    var capacity: Optional[PreparedWorkflowCapacity]
    var prepared: Optional[PreparedWorkflowStorage[Self.K, Self.B]]

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        self.gate = BlockingSpinLock()
        self.definitions = CacheList[WorkflowRegistration[Self.K, Self.B]](
            memory
        )
        self.runs = CacheList[_Run[Self.K, Self.B]](memory)
        self.memory = memory.try_clone()
        self.closed = False
        self.capacity = None
        self.prepared = None

    def __init__(
        out self,
        var storage: PreparedWorkflowStorage[Self.K, Self.B],
        memory: PreparedMemory,
    ) raises MemoryError:
        self.gate = BlockingSpinLock()
        self.definitions = storage.take_definitions()
        self.runs = storage.take_runs()
        self.memory = memory.try_clone()
        self.closed = False
        self.capacity = storage.capacity.copy()
        self.prepared = storage^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.B]()
        require_owned_capture[PreparedMemory]()


def check_identity(
    capacity: Optional[PreparedWorkflowCapacity], length: Int
) raises MemoryError:
    if (
        capacity
        and length >= 0
        and length > capacity.value().bytes_per_identity
    ):
        raise MemoryError(
            MemoryError.ValueTooLarge,
            length,
            capacity.value().bytes_per_identity,
        )


def payload_bytes(
    capacity: Optional[PreparedWorkflowCapacity],
    retained: Int,
    first: Int = -1,
    second: Int = -1,
) raises MemoryError -> Int:
    if not capacity:
        return retained
    var total = retained
    if first >= 0:
        if first > capacity.value().bytes_per_payload:
            raise MemoryError(
                MemoryError.ValueTooLarge,
                first,
                capacity.value().bytes_per_payload,
            )
        total = _checked_add(total, first)
    if second >= 0:
        if second > capacity.value().bytes_per_payload:
            raise MemoryError(
                MemoryError.ValueTooLarge,
                second,
                capacity.value().bytes_per_payload,
            )
        total = _checked_add(total, second)
    if total > capacity.value().bytes_per_run:
        raise MemoryError(
            MemoryError.ValueTooLarge, total, capacity.value().bytes_per_run
        )
    return total
