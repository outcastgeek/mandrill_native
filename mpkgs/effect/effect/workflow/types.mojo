"""Generic storage records for workflow providers.

Stored* records use the provider key K and storage lifecycle codes. Public
records in typed/wait/lifecycle modules enforce separate identity roles and
closed states, crossing this boundary through their checked conversions.
"""
from ..memory.storage import MemoryError, PreparedMemory
from ..memory.buffer import PreparedValues
from ..time.duration import UtcMillis
from ..core.capture import require_owned_capture, UnsafeAuditedCapture


from ..core.encoded import (
    EncodedValue as WorkflowStoredValue,
    EncodedBytes as WorkflowBytes,
)


struct WorkflowError(ImplicitlyCopyable, Movable):
    """A domain rejection or physical storage refusal; codes stay distinct."""

    comptime DefinitionConflict = 1
    comptime RunConflict = 2
    comptime MissingRun = 3
    comptime DefinitionMismatch = 4
    comptime TerminalRun = 5
    comptime ActivityConflict = 6
    comptime ActivityAttemptConflict = 7
    comptime SignalConflict = 8
    comptime CompensationConflict = 9
    comptime RaceConflict = 10
    comptime RaceWinnerMissing = 11
    comptime ChildConflict = 12
    comptime ExecutionExhausted = 13
    comptime StateConflict = 14
    comptime InputConsumed = 15
    comptime InvalidTransition = 16
    comptime EngineShutdown = 17
    comptime MigrationConflict = 18
    comptime Storage = 19
    comptime InvalidIdentity = 20
    var code: Int
    var memory_code: Int
    var memory_requested: Int
    var memory_available: Int
    var memory_resource: Int
    var memory_control: Bool
    var memory_key: UInt64
    var memory_region: UInt64

    def __init__(
        out self,
        code: Int,
        memory_code: Int = 0,
        *,
        requested: Int = 0,
        available: Int = 0,
        resource: Int = 0,
        control: Bool = False,
        key: UInt64 = 0,
        region: UInt64 = 0,
    ):
        self.code = code
        self.memory_code = memory_code
        self.memory_requested = requested
        self.memory_available = available
        self.memory_resource = resource
        self.memory_control = control
        self.memory_key = key
        self.memory_region = region

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        return Self(
            Self.Storage,
            error.code,
            requested=error.requested,
            available=error.available,
            resource=error.resource,
            control=error.control,
            key=error.key,
            region=error.region,
        )

    def memory_error(self) -> Optional[MemoryError]:
        if self.code != Self.Storage:
            return None
        return MemoryError(
            self.memory_code,
            self.memory_requested,
            self.memory_available,
            resource=self.memory_resource,
            control=self.memory_control,
            key=self.memory_key,
            region=self.memory_region,
        )


struct StoredWorkflowStatus:
    comptime Ready = 0
    comptime Running = 1
    comptime Suspended = 2
    comptime Completed = 3
    comptime Cancelled = 4
    comptime Abandoned = 5


@fieldwise_init
struct StoredWorkflowCheckpoint(ImplicitlyCopyable, Movable):
    var status: Int
    var execution: UInt64


@fieldwise_init
struct StoredWorkflowHandle[K: WorkflowStoredValue](
    Movable, UnsafeAuditedCapture
):
    var run: Self.K
    var definition: Self.K
    var version: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.run.try_clone(), self.definition.try_clone(), self.version
        )

    def into_parts(deinit self) -> Tuple[Self.K, Self.K, Int]:
        return (self.run^, self.definition^, self.version)

    def equals(self, other: Self) -> Bool:
        return (
            self.version == other.version
            and self.run.equals(other.run)
            and self.definition.equals(other.definition)
        )


@fieldwise_init
struct StoredWorkflowRegistration[
    K: WorkflowStoredValue, B: WorkflowStoredValue
](Movable):
    var identity: Self.K
    var version: Int
    var compatibility: Self.B

    def into_parts(deinit self) -> Tuple[Self.K, Int, Self.B]:
        return self.identity^, self.version, self.compatibility^


struct WorkflowOutcomeKind(Equatable, ImplicitlyCopyable, Movable):
    """The two terminal categories; arbitrary integer tags are not accepted."""

    var _failed: Bool
    comptime Succeeded = Self(failed=False)
    comptime Failed = Self(failed=True)

    def __init__(out self, *, failed: Bool):
        self._failed = failed

    def __eq__(self, other: Self) -> Bool:
        return self._failed == other._failed

    def __ne__(self, other: Self) -> Bool:
        return self._failed != other._failed


@fieldwise_init
struct EncodedWorkflowOutcome[B: WorkflowStoredValue](
    Movable, UnsafeAuditedCapture
):
    comptime Succeeded = WorkflowOutcomeKind.Succeeded
    comptime Failed = WorkflowOutcomeKind.Failed
    var kind: WorkflowOutcomeKind
    var payload: Self.B

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.kind, self.payload.try_clone())

    def equals(self, other: Self) -> Bool:
        return self.kind == other.kind and self.payload.equals(other.payload)


@fieldwise_init
struct StoredWorkflowHead[K: WorkflowStoredValue, B: WorkflowStoredValue = K](
    Movable
):
    var handle: StoredWorkflowHandle[Self.K]
    var compatibility: Self.B
    var encoded_input: Self.B
    var outcome: Optional[EncodedWorkflowOutcome[Self.B]]
    var status: Int
    var execution: UInt64
    var history_revision: UInt64
    var waiting_on: Optional[StoredWorkflowWait[Self.K]]
    var wake_reason: Optional[StoredWorkflowWakeReason[Self.K]]
    var deadline: Optional[StoredRecordedDeadline[Self.K]]

    def checkpoint(self) -> StoredWorkflowCheckpoint:
        return StoredWorkflowCheckpoint(self.status, self.execution)

    def into_parts(
        deinit self,
    ) -> Tuple[
        StoredWorkflowHandle[Self.K],
        Self.B,
        Self.B,
        Optional[EncodedWorkflowOutcome[Self.B]],
        Int,
        UInt64,
        UInt64,
        Optional[StoredWorkflowWait[Self.K]],
        Optional[StoredWorkflowWakeReason[Self.K]],
        Optional[StoredRecordedDeadline[Self.K]],
    ]:
        return (
            self.handle^,
            self.compatibility^,
            self.encoded_input^,
            self.outcome^,
            self.status,
            self.execution,
            self.history_revision,
            self.waiting_on^,
            self.wake_reason^,
            self.deadline^,
        )


@fieldwise_init
struct StoredRecordedActivity[K: WorkflowStoredValue, B: WorkflowStoredValue](
    Movable
):
    var identity: Self.K
    var attempt: Int
    var encoded_input: Self.B
    var outcome: EncodedWorkflowOutcome[Self.B]

    def into_parts(
        deinit self,
    ) -> Tuple[Self.K, Int, Self.B, EncodedWorkflowOutcome[Self.B]]:
        return (
            self.identity^,
            self.attempt,
            self.encoded_input^,
            self.outcome^,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.identity.try_clone(),
            self.attempt,
            self.encoded_input.try_clone(),
            self.outcome.try_clone(),
        )


@fieldwise_init
struct StoredRecordedDeadline[K: WorkflowStoredValue](Movable):
    var identity: Self.K
    var at: UtcMillis

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.identity.try_clone(), self.at)

    def into_parts(deinit self) -> Tuple[Self.K, UtcMillis]:
        return (self.identity^, self.at)


struct DeadlineWait(ImplicitlyCopyable, Movable):
    var _due: Bool

    @staticmethod
    def due() -> Self:
        return Self(True)

    @staticmethod
    def waiting() -> Self:
        return Self(False)

    def __init__(out self, due: Bool):
        self._due = due

    def is_due(self) -> Bool:
        return self._due

    def is_waiting(self) -> Bool:
        return not self._due


@fieldwise_init
struct StoredWorkflowWait[K: WorkflowStoredValue](Movable):
    comptime Signal = 0
    comptime Deadline = 1
    comptime Child = 2
    var kind: Int
    var identity: Self.K
    var version: Int
    var at: Int

    def into_parts(deinit self) -> Tuple[Int, Self.K, Int, Int]:
        return (self.kind, self.identity^, self.version, self.at)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.kind, self.identity.try_clone(), self.version, self.at)


@fieldwise_init
struct StoredWorkflowWakeReason[K: WorkflowStoredValue](
    Movable, UnsafeAuditedCapture
):
    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    comptime Signal = 0
    comptime Deadline = 1
    comptime Child = 2
    comptime Manual = 3
    var kind: Int
    var identity: Optional[Self.K]
    var version: Int
    var at: Int

    def into_parts(deinit self) -> Tuple[Int, Optional[Self.K], Int, Int]:
        return (self.kind, self.identity^, self.version, self.at)

    def try_clone(self) raises MemoryError -> Self:
        var identity: Optional[Self.K] = None
        if case .some(ref value) = self.identity:
            identity = value.try_clone()
        return Self(self.kind, identity^, self.version, self.at)


@fieldwise_init
struct StoredRecordedSignal[K: WorkflowStoredValue, B: WorkflowStoredValue](
    Movable
):
    var identity: Self.K
    var version: Int
    var payload: Self.B

    def into_parts(deinit self) -> Tuple[Self.K, Int, Self.B]:
        return (self.identity^, self.version, self.payload^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.identity.try_clone(), self.version, self.payload.try_clone()
        )


struct CancellationOutcome:
    comptime Cancelled = 0
    comptime AlreadyCancelled = 1
    comptime Active = 2
    comptime AlreadyCompleted = 3


@fieldwise_init
struct StoredRecordedChild[K: WorkflowStoredValue, B: WorkflowStoredValue](
    Movable
):
    """Internal retained child history; typed adapters validate identity roles.
    """

    var handle: StoredWorkflowHandle[Self.K]
    var encoded_input: Self.B

    def into_parts(deinit self) -> Tuple[StoredWorkflowHandle[Self.K], Self.B]:
        return self.handle^, self.encoded_input^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.handle.try_clone(), self.encoded_input.try_clone())

    def equals(self, other: Self) -> Bool:
        return self.handle.equals(other.handle) and self.encoded_input.equals(
            other.encoded_input
        )


struct CompensationState[B: WorkflowStoredValue](Movable):
    """Pending or a complete owned encoded outcome, with no independent tag."""

    var _outcome: Optional[EncodedWorkflowOutcome[Self.B]]

    def __init__(
        out self,
        *,
        var unsafe_outcome: Optional[EncodedWorkflowOutcome[Self.B]],
    ):
        self._outcome = unsafe_outcome^

    @staticmethod
    def pending() -> Self:
        return Self(unsafe_outcome=None)

    @staticmethod
    def completed(var outcome: EncodedWorkflowOutcome[Self.B]) -> Self:
        return Self(unsafe_outcome=outcome^)

    def is_pending(self) -> Bool:
        return not Bool(self._outcome)

    def try_clone(self) raises MemoryError -> Self:
        if self._outcome:
            return Self.completed(self._outcome.value().try_clone())
        return Self.pending()

    def outcome(ref self) -> ref[self] Optional[EncodedWorkflowOutcome[Self.B]]:
        return self._outcome

    def into_outcome(deinit self) -> Optional[EncodedWorkflowOutcome[Self.B]]:
        return self._outcome^

    def equals(self, other: Self) -> Bool:
        if Bool(self._outcome) != Bool(other._outcome):
            return False
        if self._outcome:
            return self._outcome.value().equals(other._outcome.value())
        return True


@fieldwise_init
struct StoredRecordedCompensation[
    K: WorkflowStoredValue, B: WorkflowStoredValue
](Movable):
    var identity: Self.K
    var order: Int
    var state: CompensationState[Self.B]

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.identity.try_clone(), self.order, self.state.try_clone()
        )

    def into_parts(
        deinit self,
    ) -> Tuple[Self.K, Int, CompensationState[Self.B]]:
        var order = self.order
        return self.identity^, order, self.state^


@fieldwise_init
struct StoredRecordedRace[K: WorkflowStoredValue](Movable):
    var identity: Self.K
    var winner: Self.K
    var attempt: Int

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.identity.try_clone(), self.winner.try_clone(), self.attempt
        )

    def into_parts(deinit self) -> Tuple[Self.K, Self.K, Int]:
        var attempt = self.attempt
        return self.identity^, self.winner^, attempt


trait WorkflowEngine(Movable):
    """Atomic provider operations behind cold public workflow Effects."""

    comptime Error: Movable & Deinitable
    comptime Key: WorkflowStoredValue
    comptime Bytes: WorkflowStoredValue

    def register_now(
        self, registration: StoredWorkflowRegistration[Self.Key, Self.Bytes]
    ) raises Self.Error:
        ...

    def start_now(
        self, handle: StoredWorkflowHandle[Self.Key], input: Self.Bytes
    ) raises Self.Error -> StoredWorkflowHead[Self.Key, Self.Bytes]:
        ...

    def resume_now(
        self,
        run: Self.Key,
        checkpoint: Optional[StoredWorkflowCheckpoint],
        memory: PreparedMemory,
    ) raises Self.Error -> Optional[WorkflowSnapshot[Self.Key, Self.Bytes]]:
        ...

    def pending_compensations_now(
        self, run: Self.Key, memory: PreparedMemory
    ) raises Self.Error -> PreparedValues[
        StoredRecordedCompensation[Self.Key, Self.Bytes]
    ]:
        ...

    def start_snapshot_now(
        self,
        handle: StoredWorkflowHandle[Self.Key],
        input: Self.Bytes,
        memory: PreparedMemory,
    ) raises Self.Error -> WorkflowSnapshot[Self.Key, Self.Bytes]:
        ...

    def transition_snapshot_now(
        self,
        run: Self.Key,
        expected: StoredWorkflowCheckpoint,
        next_status: Int,
        memory: PreparedMemory,
    ) raises Self.Error -> WorkflowSnapshot[Self.Key, Self.Bytes]:
        ...

    def complete_snapshot_now(
        self,
        run: Self.Key,
        outcome: EncodedWorkflowOutcome[Self.Bytes],
        memory: PreparedMemory,
    ) raises Self.Error -> WorkflowSnapshot[Self.Key, Self.Bytes]:
        ...

    def inspect_now(
        self, run: Self.Key
    ) raises Self.Error -> Optional[StoredWorkflowHead[Self.Key, Self.Bytes]]:
        ...

    def transition_now(
        self,
        run: Self.Key,
        expected: StoredWorkflowCheckpoint,
        next_status: Int,
    ) raises Self.Error -> StoredWorkflowHead[Self.Key, Self.Bytes]:
        ...

    def inspect_activity_now(
        self, run: Self.Key, identity: Self.Key, attempt: Int
    ) raises Self.Error -> Optional[
        StoredRecordedActivity[Self.Key, Self.Bytes]
    ]:
        ...

    def record_activity_now(
        self,
        run: Self.Key,
        activity: StoredRecordedActivity[Self.Key, Self.Bytes],
    ) raises Self.Error -> StoredRecordedActivity[Self.Key, Self.Bytes]:
        ...

    def complete_now(
        self, run: Self.Key, outcome: EncodedWorkflowOutcome[Self.Bytes]
    ) raises Self.Error -> StoredWorkflowHead[Self.Key, Self.Bytes]:
        ...

    def deliver_signal_now(
        self, run: Self.Key, signal: StoredRecordedSignal[Self.Key, Self.Bytes]
    ) raises Self.Error -> StoredRecordedSignal[Self.Key, Self.Bytes]:
        ...

    def inspect_signal_now(
        self, run: Self.Key, identity: Self.Key, version: Int
    ) raises Self.Error -> Optional[StoredRecordedSignal[Self.Key, Self.Bytes]]:
        ...

    def wait_signal_now(
        self, run: Self.Key, identity: Self.Key, version: Int
    ) raises Self.Error -> Optional[StoredRecordedSignal[Self.Key, Self.Bytes]]:
        ...

    def wait_deadline_now(
        self,
        run: Self.Key,
        deadline: StoredRecordedDeadline[Self.Key],
        now: UtcMillis,
    ) raises Self.Error -> DeadlineWait:
        ...

    def set_deadline_now(
        self,
        run: Self.Key,
        deadline: StoredRecordedDeadline[Self.Key],
        memory: PreparedMemory,
    ) raises Self.Error -> WorkflowSnapshot[Self.Key, Self.Bytes]:
        ...

    def clear_deadline_now(
        self,
        run: Self.Key,
        expected: StoredRecordedDeadline[Self.Key],
        memory: PreparedMemory,
    ) raises Self.Error -> StoredDeadlineClear[Self.Key, Self.Bytes]:
        ...

    def wake_deadline_now(
        self,
        run: Self.Key,
        expected: StoredRecordedDeadline[Self.Key],
        now: UtcMillis,
        memory: PreparedMemory,
    ) raises Self.Error -> StoredDeadlineWake[Self.Key, Self.Bytes]:
        ...

    def wake_due_now(
        self, now: UtcMillis, memory: PreparedMemory
    ) raises Self.Error -> PreparedValues[Self.Key]:
        ...

    def register_compensation_now(
        self, run: Self.Key, identity: Self.Key, order: Int
    ) raises Self.Error -> StoredRecordedCompensation[Self.Key, Self.Bytes]:
        ...

    def finish_compensation_now(
        self,
        run: Self.Key,
        identity: Self.Key,
        outcome: EncodedWorkflowOutcome[Self.Bytes],
    ) raises Self.Error -> StoredRecordedCompensation[Self.Key, Self.Bytes]:
        ...

    def link_child_now(
        self, run: Self.Key, child: StoredRecordedChild[Self.Key, Self.Bytes]
    ) raises Self.Error -> StoredRecordedChild[Self.Key, Self.Bytes]:
        ...

    def wait_child_now(
        self, run: Self.Key, child: Self.Key
    ) raises Self.Error -> ChildWait[ChildTerminal[Self.Bytes]]:
        ...

    def cancel_now(
        self, run: Self.Key, force: Bool = False
    ) raises Self.Error -> Int:
        ...

    def read_snapshot_now(
        self, run: Self.Key, memory: PreparedMemory
    ) raises Self.Error -> Optional[WorkflowSnapshot[Self.Key, Self.Bytes]]:
        ...

    def transition_checked_now(
        self,
        run: Self.Key,
        expected: StoredWorkflowCheckpoint,
        expected_outcome: Optional[EncodedWorkflowOutcome[Self.Bytes]],
        next_status: Int,
    ) raises Self.Error -> StoredWorkflowHead[Self.Key, Self.Bytes]:
        ...

    def transition_snapshot_checked_now(
        self,
        run: Self.Key,
        expected: StoredWorkflowCheckpoint,
        expected_outcome: Optional[EncodedWorkflowOutcome[Self.Bytes]],
        next_status: Int,
        memory: PreparedMemory,
    ) raises Self.Error -> WorkflowSnapshot[Self.Key, Self.Bytes]:
        ...

    def inspect_race_now(
        self, run: Self.Key, identity: Self.Key
    ) raises Self.Error -> Optional[StoredRecordedRace[Self.Key]]:
        ...

    def record_race_now(
        self, run: Self.Key, race: StoredRecordedRace[Self.Key]
    ) raises Self.Error -> StoredRecordedRace[Self.Key]:
        ...


trait HasWorkflowEngine(Movable):
    comptime Engine: WorkflowEngine

    def workflow_engine(ref self) -> ref[self] Self.Engine:
        ...


trait DurableWorkflowEngine(WorkflowEngine):
    """Provider warranty that acknowledged records survive its stated restart boundary.
    """

    pass


@fieldwise_init
struct StoredDeadlineWake[K: WorkflowStoredValue, B: WorkflowStoredValue](
    Movable
):
    var changed: Bool
    var snapshot: WorkflowSnapshot[Self.K, Self.B]

    def into_parts(
        deinit self,
    ) -> Tuple[Bool, WorkflowSnapshot[Self.K, Self.B]]:
        return self.changed, self.snapshot^


@fieldwise_init
struct StoredDeadlineClear[K: WorkflowStoredValue, B: WorkflowStoredValue](
    Movable
):
    var changed: Bool
    var snapshot: WorkflowSnapshot[Self.K, Self.B]

    def into_parts(
        deinit self,
    ) -> Tuple[Bool, WorkflowSnapshot[Self.K, Self.B]]:
        return self.changed, self.snapshot^


from .journal.child_values import ChildWait, ChildTerminal

from .history import StoredWorkflowSnapshot as WorkflowSnapshot


# Compatibility spellings refer to the same canonical storage/command types.
# Checked public records retain their own role-specific identity and conversions.
comptime WorkflowStatus = StoredWorkflowStatus
comptime WorkflowCheckpoint = StoredWorkflowCheckpoint
comptime WorkflowHandle = StoredWorkflowHandle
comptime WorkflowRegistration = StoredWorkflowRegistration
comptime WorkflowHead = StoredWorkflowHead
comptime RecordedActivity = StoredRecordedActivity
comptime RecordedDeadline = StoredRecordedDeadline
comptime WorkflowWait = StoredWorkflowWait
comptime WorkflowWakeReason = StoredWorkflowWakeReason
comptime RecordedSignal = StoredRecordedSignal
comptime RecordedChild = StoredRecordedChild
comptime RecordedCompensation = StoredRecordedCompensation
comptime RecordedRace = StoredRecordedRace
comptime DeadlineWake = StoredDeadlineWake
comptime DeadlineClear = StoredDeadlineClear
