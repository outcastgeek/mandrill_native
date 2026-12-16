"""Transport-neutral workflow command/reply owners and regional snapshot dispatch."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.builtin.rebind import rebind_var
from ..core.computation import Effect, EffectConstruction, Exit
from ..core.outcome import FailureReason, Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.identity import _ErasedIdentity
from ..core.encoded import EncodedBytes
from ..memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryError,
    Reservation,
    SharedSlot,
)
from ..memory.buffer import PreparedValues
from ..time.duration import UtcMillis
from .identity import (
    WorkflowRunId,
    WorkflowActivityId,
    WorkflowSignalId,
    WorkflowCompensationId,
    WorkflowRaceId,
    WorkflowVersion,
)
from .typed import WorkflowHandle, RecordedActivity
from .signals import RecordedSignal, SignalWait
from .children import RecordedChild
from .typed_activity import ActivityAttempt
from .wait import RecordedDeadline
from .types import (
    StoredWorkflowCheckpoint as _RawCheckpoint,
    WorkflowEngine,
    HasWorkflowEngine,
    WorkflowError,
    DeadlineWait,
    EncodedWorkflowOutcome,
)
from .types import (
    StoredWorkflowHandle as _RawHandle,
    StoredRecordedActivity as _RawActivity,
    StoredRecordedChild as _RawChild,
    StoredRecordedSignal as _RawSignal,
    StoredRecordedRace as _RawRace,
    StoredRecordedCompensation as _RawCompensation,
    StoredRecordedDeadline as _RawDeadline,
    StoredDeadlineClear as _RawClear,
    StoredDeadlineWake as _RawWake,
)
from .typed import _conversion_failure
from .snapshot import WorkflowSnapshot, RecordedCompensation, RecordedRace
from .lifecycle_types import WorkflowCheckpoint, WorkflowStatus
from .journal.child_values import ChildWait, ChildTerminal
from .history import StoredWorkflowSnapshot as _RawSnapshot
from .engine import PreparedWorkflowEngine
from .deadlines import DeadlineClear

comptime Snapshot = WorkflowSnapshot[EncodedBytes]
comptime Compensation = RecordedCompensation[EncodedBytes]
comptime Race = RecordedRace


@fieldwise_init
struct WorkflowStart(Movable):
    var handle: WorkflowHandle
    var input: EncodedBytes

    def into_parts(deinit self) -> Tuple[WorkflowHandle, EncodedBytes]:
        return Tuple[WorkflowHandle, EncodedBytes](self.handle^, self.input^)


@fieldwise_init
struct WorkflowActivityCommand(Movable):
    """Transport command carrying a recorded activity, separate from its definition.
    """

    var run: WorkflowRunId
    var record: RecordedActivity[EncodedBytes]

    def into_parts(
        deinit self,
    ) -> Tuple[WorkflowRunId, RecordedActivity[EncodedBytes]]:
        return Tuple[WorkflowRunId, RecordedActivity[EncodedBytes]](
            self.run^, self.record^
        )


@fieldwise_init
struct WorkflowChild(Movable):
    var parent: WorkflowRunId
    var record: RecordedChild[EncodedBytes]

    def into_parts(
        deinit self,
    ) -> Tuple[WorkflowRunId, RecordedChild[EncodedBytes]]:
        return Tuple[WorkflowRunId, RecordedChild[EncodedBytes]](
            self.parent^, self.record^
        )


@fieldwise_init
struct WorkflowWaitChild(Movable):
    var parent: WorkflowRunId
    var child: WorkflowRunId

    def into_parts(deinit self) -> Tuple[WorkflowRunId, WorkflowRunId]:
        return Tuple[WorkflowRunId, WorkflowRunId](self.parent^, self.child^)


@fieldwise_init
struct WorkflowInspectActivity(Movable):
    var run: WorkflowRunId
    var activity: WorkflowActivityId
    var attempt: ActivityAttempt

    def into_parts(
        deinit self,
    ) -> Tuple[WorkflowRunId, WorkflowActivityId, ActivityAttempt]:
        return Tuple[WorkflowRunId, WorkflowActivityId, ActivityAttempt](
            self.run^, self.activity^, self.attempt^
        )


@fieldwise_init
struct WorkflowSignal(Movable):
    var run: WorkflowRunId
    var record: RecordedSignal[EncodedBytes]

    def into_parts(
        deinit self,
    ) -> Tuple[WorkflowRunId, RecordedSignal[EncodedBytes]]:
        return Tuple[WorkflowRunId, RecordedSignal[EncodedBytes]](
            self.run^, self.record^
        )


@fieldwise_init
struct WorkflowInspectSignal(Movable):
    var run: WorkflowRunId
    var signal: WorkflowSignalId
    var version: WorkflowVersion

    def into_parts(
        deinit self,
    ) -> Tuple[WorkflowRunId, WorkflowSignalId, WorkflowVersion]:
        return Tuple[WorkflowRunId, WorkflowSignalId, WorkflowVersion](
            self.run^, self.signal^, self.version^
        )


@fieldwise_init
struct WorkflowWaitSignal(Movable):
    var run: WorkflowRunId
    var signal: WorkflowSignalId
    var version: WorkflowVersion

    def into_parts(
        deinit self,
    ) -> Tuple[WorkflowRunId, WorkflowSignalId, WorkflowVersion]:
        return Tuple[WorkflowRunId, WorkflowSignalId, WorkflowVersion](
            self.run^, self.signal^, self.version^
        )


@fieldwise_init
struct WorkflowResume(Movable):
    var run: WorkflowRunId
    var checkpoint: Optional[WorkflowCheckpoint[EncodedBytes]]

    def into_parts(
        deinit self,
    ) -> Tuple[WorkflowRunId, Optional[WorkflowCheckpoint[EncodedBytes]]]:
        return Tuple[WorkflowRunId, Optional[WorkflowCheckpoint[EncodedBytes]]](
            self.run^, self.checkpoint^
        )


@fieldwise_init
struct WorkflowTransition(Movable):
    var run: WorkflowRunId
    var expected: WorkflowCheckpoint[EncodedBytes]
    var next: WorkflowStatus[EncodedBytes]

    def into_parts(
        deinit self,
    ) -> Tuple[
        WorkflowRunId,
        WorkflowCheckpoint[EncodedBytes],
        WorkflowStatus[EncodedBytes],
    ]:
        return Tuple[
            WorkflowRunId,
            WorkflowCheckpoint[EncodedBytes],
            WorkflowStatus[EncodedBytes],
        ](self.run^, self.expected^, self.next^)


@fieldwise_init
struct WorkflowCancel(Movable):
    var run: WorkflowRunId

    def into_parts(deinit self) -> WorkflowRunId:
        return self.run^


@fieldwise_init
struct WorkflowForceInterrupt(Movable):
    var run: WorkflowRunId

    def into_parts(deinit self) -> WorkflowRunId:
        return self.run^


@fieldwise_init
struct WorkflowDeadline(Movable):
    var run: WorkflowRunId
    var deadline: RecordedDeadline

    def into_parts(deinit self) -> Tuple[WorkflowRunId, RecordedDeadline]:
        return Tuple[WorkflowRunId, RecordedDeadline](self.run^, self.deadline^)


@fieldwise_init
struct WorkflowClearDeadline(Movable):
    var run: WorkflowRunId
    var expected: RecordedDeadline

    def into_parts(deinit self) -> Tuple[WorkflowRunId, RecordedDeadline]:
        return Tuple[WorkflowRunId, RecordedDeadline](self.run^, self.expected^)


@fieldwise_init
struct WorkflowWaitDeadline(Movable):
    var run: WorkflowRunId
    var deadline: RecordedDeadline
    var now: UtcMillis

    def into_parts(
        deinit self,
    ) -> Tuple[WorkflowRunId, RecordedDeadline, UtcMillis]:
        return Tuple[WorkflowRunId, RecordedDeadline, UtcMillis](
            self.run^, self.deadline^, self.now^
        )


@fieldwise_init
struct WorkflowWakeDue(Movable):
    var run: WorkflowRunId
    var expected: RecordedDeadline
    var now: UtcMillis

    def into_parts(
        deinit self,
    ) -> Tuple[WorkflowRunId, RecordedDeadline, UtcMillis]:
        return Tuple[WorkflowRunId, RecordedDeadline, UtcMillis](
            self.run^, self.expected^, self.now^
        )


@fieldwise_init
struct WorkflowRegisterCompensation(Movable):
    var run: WorkflowRunId
    var identity: WorkflowCompensationId
    var order: ActivityAttempt

    def into_parts(
        deinit self,
    ) -> Tuple[WorkflowRunId, WorkflowCompensationId, ActivityAttempt]:
        return Tuple[WorkflowRunId, WorkflowCompensationId, ActivityAttempt](
            self.run^, self.identity^, self.order^
        )


@fieldwise_init
struct WorkflowFinishCompensation(Movable):
    var run: WorkflowRunId
    var identity: WorkflowCompensationId
    var outcome: EncodedWorkflowOutcome[EncodedBytes]

    def into_parts(
        deinit self,
    ) -> Tuple[
        WorkflowRunId,
        WorkflowCompensationId,
        EncodedWorkflowOutcome[EncodedBytes],
    ]:
        return Tuple[
            WorkflowRunId,
            WorkflowCompensationId,
            EncodedWorkflowOutcome[EncodedBytes],
        ](self.run^, self.identity^, self.outcome^)


@fieldwise_init
struct WorkflowPendingCompensations(Movable):
    var run: WorkflowRunId

    def into_parts(deinit self) -> WorkflowRunId:
        return self.run^


@fieldwise_init
struct WorkflowInspectRace(Movable):
    var run: WorkflowRunId
    var identity: WorkflowRaceId

    def into_parts(deinit self) -> Tuple[WorkflowRunId, WorkflowRaceId]:
        return Tuple[WorkflowRunId, WorkflowRaceId](self.run^, self.identity^)


@fieldwise_init
struct WorkflowRecordRace(Movable):
    var run: WorkflowRunId
    var record: Race

    def into_parts(deinit self) -> Tuple[WorkflowRunId, Race]:
        return Tuple[WorkflowRunId, Race](self.run^, self.record^)


@fieldwise_init
struct WorkflowInspect(Movable):
    var run: WorkflowRunId

    def into_parts(deinit self) -> WorkflowRunId:
        return self.run^

    def into_run(deinit self) -> WorkflowRunId:
        return self.run^


@fieldwise_init
struct WorkflowComplete(Movable):
    var run: WorkflowRunId
    var outcome: EncodedWorkflowOutcome[EncodedBytes]

    def into_parts(
        deinit self,
    ) -> Tuple[WorkflowRunId, EncodedWorkflowOutcome[EncodedBytes]]:
        return Tuple[WorkflowRunId, EncodedWorkflowOutcome[EncodedBytes]](
            self.run^, self.outcome^
        )


struct WorkflowCommand(Movable):
    comptime Arms = Variant[
        WorkflowStart,
        WorkflowActivityCommand,
        WorkflowChild,
        WorkflowWaitChild,
        WorkflowInspectActivity,
        WorkflowSignal,
        WorkflowInspectSignal,
        WorkflowWaitSignal,
        WorkflowResume,
        WorkflowTransition,
        WorkflowCancel,
        WorkflowForceInterrupt,
        WorkflowDeadline,
        WorkflowClearDeadline,
        WorkflowWaitDeadline,
        WorkflowWakeDue,
        WorkflowRegisterCompensation,
        WorkflowFinishCompensation,
        WorkflowPendingCompensations,
        WorkflowInspectRace,
        WorkflowRecordRace,
        WorkflowInspect,
        WorkflowComplete,
    ]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^

    def with_run[
        B: Movable & Deinitable, F: def(WorkflowRunId) -> B
    ](self, inspect: F) -> B:
        if self._arm.isa[WorkflowStart]():
            return inspect(self._arm[WorkflowStart].handle.run)
        if self._arm.isa[WorkflowActivityCommand]():
            return inspect(self._arm[WorkflowActivityCommand].run)
        if self._arm.isa[WorkflowChild]():
            return inspect(self._arm[WorkflowChild].parent)
        if self._arm.isa[WorkflowWaitChild]():
            return inspect(self._arm[WorkflowWaitChild].parent)
        if self._arm.isa[WorkflowInspectActivity]():
            return inspect(self._arm[WorkflowInspectActivity].run)
        if self._arm.isa[WorkflowSignal]():
            return inspect(self._arm[WorkflowSignal].run)
        if self._arm.isa[WorkflowInspectSignal]():
            return inspect(self._arm[WorkflowInspectSignal].run)
        if self._arm.isa[WorkflowWaitSignal]():
            return inspect(self._arm[WorkflowWaitSignal].run)
        if self._arm.isa[WorkflowResume]():
            return inspect(self._arm[WorkflowResume].run)
        if self._arm.isa[WorkflowTransition]():
            return inspect(self._arm[WorkflowTransition].run)
        if self._arm.isa[WorkflowCancel]():
            return inspect(self._arm[WorkflowCancel].run)
        if self._arm.isa[WorkflowForceInterrupt]():
            return inspect(self._arm[WorkflowForceInterrupt].run)
        if self._arm.isa[WorkflowDeadline]():
            return inspect(self._arm[WorkflowDeadline].run)
        if self._arm.isa[WorkflowClearDeadline]():
            return inspect(self._arm[WorkflowClearDeadline].run)
        if self._arm.isa[WorkflowWaitDeadline]():
            return inspect(self._arm[WorkflowWaitDeadline].run)
        if self._arm.isa[WorkflowWakeDue]():
            return inspect(self._arm[WorkflowWakeDue].run)
        if self._arm.isa[WorkflowRegisterCompensation]():
            return inspect(self._arm[WorkflowRegisterCompensation].run)
        if self._arm.isa[WorkflowFinishCompensation]():
            return inspect(self._arm[WorkflowFinishCompensation].run)
        if self._arm.isa[WorkflowPendingCompensations]():
            return inspect(self._arm[WorkflowPendingCompensations].run)
        if self._arm.isa[WorkflowInspectRace]():
            return inspect(self._arm[WorkflowInspectRace].run)
        if self._arm.isa[WorkflowRecordRace]():
            return inspect(self._arm[WorkflowRecordRace].run)
        if self._arm.isa[WorkflowInspect]():
            return inspect(self._arm[WorkflowInspect].run)
        return inspect(self._arm[WorkflowComplete].run)


trait HasWorkflowReplyStorage(Movable):
    def workflow_reply_storage(ref self) -> ref[self] PreparedMemory:
        ...


struct WorkflowSnapshotReply(Movable):
    # No alias constructor/clone is exposed: into_snapshot always has the sole owner.
    var _snapshot: SharedSlot[Snapshot]

    def __init__(
        out self, var reservation: Reservation[Snapshot], var snapshot: Snapshot
    ):
        self._snapshot = reservation^.initialize(snapshot^).share()

    @staticmethod
    def from_reserved(
        var reservation: Reservation[Snapshot], var snapshot: Snapshot
    ) -> Self:
        return Self(reservation^, snapshot^)

    def as_snapshot(self) -> ref[self._snapshot] Snapshot:
        return self._snapshot.value()

    def into_snapshot(deinit self) -> Snapshot:
        var snapshot = self._snapshot^.into_inner()
        return snapshot.take()


@fieldwise_init
struct _ReplyAccepted(Movable):
    pass


@fieldwise_init
struct _ReplySnapshot(Movable):
    var value: Optional[WorkflowSnapshotReply]

    def take(deinit self) -> Optional[WorkflowSnapshotReply]:
        return self.value^


@fieldwise_init
struct _ReplyActivity(Movable):
    var value: Optional[RecordedActivity[EncodedBytes]]


@fieldwise_init
struct _ReplySignal(Movable):
    var value: Optional[RecordedSignal[EncodedBytes]]


@fieldwise_init
struct _ReplySignalWait(Movable):
    var value: SignalWait[EncodedBytes]


@fieldwise_init
struct _ReplyChildWait(Movable):
    var value: ChildWait[ChildTerminal[EncodedBytes]]


@fieldwise_init
struct _ReplyDeadlineWait(Movable):
    var value: DeadlineWait


@fieldwise_init
struct _ReplyDeadlineClear(Movable):
    var value: DeadlineClear[EncodedBytes]


@fieldwise_init
struct _ReplyCompensation(Movable):
    var value: Compensation


@fieldwise_init
struct _ReplyCompensations(Movable):
    var value: PreparedValues[Compensation]


@fieldwise_init
struct _ReplyRace(Movable):
    var value: Optional[Race]


@fieldwise_init
struct _ReplyCancellation(Movable):
    var value: Int


struct WorkflowReply(Movable):
    comptime Arms = Variant[
        _ReplyAccepted,
        _ReplySnapshot,
        _ReplyActivity,
        _ReplySignal,
        _ReplySignalWait,
        _ReplyChildWait,
        _ReplyDeadlineWait,
        _ReplyDeadlineClear,
        _ReplyCompensation,
        _ReplyCompensations,
        _ReplyRace,
        _ReplyCancellation,
    ]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^

    @staticmethod
    def accepted() -> Self:
        return Self(_ReplyAccepted())

    def into_snapshot(deinit self) -> Optional[WorkflowSnapshotReply]:
        if not self._arm.isa[_ReplySnapshot]():
            return None
        return self._arm^.unwrap[_ReplySnapshot]().take()

    comptime Accepted = 1
    comptime Snapshot = 2
    comptime Activity = 3
    comptime Signal = 4
    comptime SignalWait = 5
    comptime ChildWait = 6
    comptime DeadlineWait = 7
    comptime DeadlineClear = 8
    comptime Compensation = 9
    comptime Compensations = 10
    comptime Race = 11
    comptime Cancellation = 12

    def kind(self) -> Int:
        if self._arm.isa[_ReplyAccepted]():
            return Self.Accepted
        if self._arm.isa[_ReplySnapshot]():
            return Self.Snapshot
        if self._arm.isa[_ReplyActivity]():
            return Self.Activity
        if self._arm.isa[_ReplySignal]():
            return Self.Signal
        if self._arm.isa[_ReplySignalWait]():
            return Self.SignalWait
        if self._arm.isa[_ReplyChildWait]():
            return Self.ChildWait
        if self._arm.isa[_ReplyDeadlineWait]():
            return Self.DeadlineWait
        if self._arm.isa[_ReplyDeadlineClear]():
            return Self.DeadlineClear
        if self._arm.isa[_ReplyCompensation]():
            return Self.Compensation
        if self._arm.isa[_ReplyCompensations]():
            return Self.Compensations
        if self._arm.isa[_ReplyRace]():
            return Self.Race
        return Self.Cancellation


@fieldwise_init
struct _EngineError[E: Movable & Deinitable](Movable):
    var error: Self.E


@fieldwise_init
struct _Consumed(Movable):
    pass


struct ClusterWorkflowError[E: Movable & Deinitable](Movable):
    var _arm: Variant[_EngineError[Self.E], MemoryError, _Consumed]

    def __init__(
        out self, var arm: Variant[_EngineError[Self.E], MemoryError, _Consumed]
    ):
        self._arm = arm^

    @staticmethod
    def engine(var error: Self.E) -> Self:
        return Self(_EngineError[Self.E](error^))

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Consumed())

    def is_engine(self) -> Bool:
        return self._arm.isa[_EngineError[Self.E]]()

    def engine_error(self) -> ref[self._arm[_EngineError[Self.E]].error] Self.E:
        return self._arm[_EngineError[Self.E]].error

    def is_memory(self) -> Bool:
        return self._arm.isa[MemoryError]()

    def is_input_consumed(self) -> Bool:
        return self._arm.isa[_Consumed]()


# Engine role normalization is justified only by dispatch's canonical-role assertions.
def _run[
    R: HasMemory & HasWorkflowEngine
](var identity: WorkflowRunId) -> R.Engine.Key:
    return rebind_var[R.Engine.Key](
        _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](identity^)
    )


def _activity[
    R: HasMemory & HasWorkflowEngine
](var identity: WorkflowActivityId) -> R.Engine.Key:
    return rebind_var[R.Engine.Key](
        _ErasedIdentity.from_stable[WorkflowActivityId.RoleType, 3](identity^)
    )


def _signal[
    R: HasMemory & HasWorkflowEngine
](var identity: WorkflowSignalId) -> R.Engine.Key:
    return rebind_var[R.Engine.Key](
        _ErasedIdentity.from_stable[WorkflowSignalId.RoleType, 4](identity^)
    )


def _compensation[
    R: HasMemory & HasWorkflowEngine
](var identity: WorkflowCompensationId) -> R.Engine.Key:
    return rebind_var[R.Engine.Key](
        _ErasedIdentity.from_stable[WorkflowCompensationId.RoleType, 6](
            identity^
        )
    )


def _race[
    R: HasMemory & HasWorkflowEngine
](var identity: WorkflowRaceId) -> R.Engine.Key:
    return rebind_var[R.Engine.Key](
        _ErasedIdentity.from_stable[WorkflowRaceId.RoleType, 7](identity^)
    )


def _snapshot_reply[
    R: HasMemory & HasWorkflowEngine
](
    var raw: Optional[_RawSnapshot[R.Engine.Key, R.Engine.Bytes]],
    var reservation: Optional[Reservation[Snapshot]],
    memory: PreparedMemory,
) -> Exit[WorkflowReply, ClusterWorkflowError[R.Engine.Error]]:
    comptime Error = ClusterWorkflowError[R.Engine.Error]
    var reply: Optional[WorkflowSnapshotReply] = None
    if raw:
        var typed: Snapshot
        try:
            typed = Snapshot.project(
                rebind_var[_RawSnapshot[_ErasedIdentity, EncodedBytes]](
                    raw.take()
                ),
                memory,
            )
        except issue:
            if issue.isa[MemoryError]():
                return .failure(
                    .expected(Error.memory(issue^.unwrap[MemoryError]()))
                )
            return .failure(
                _conversion_failure[Error](issue^.unwrap[WorkflowError]())
            )
        reply = WorkflowSnapshotReply.from_reserved(reservation.take(), typed^)
    return .success(WorkflowReply(_ReplySnapshot(reply^)))


def _activity_reply[
    R: HasMemory & HasWorkflowEngine
](var raw: Optional[_RawActivity[R.Engine.Key, R.Engine.Bytes]]) -> Exit[
    WorkflowReply, ClusterWorkflowError[R.Engine.Error]
]:
    var result: Optional[RecordedActivity[EncodedBytes]] = None
    if raw:
        try:
            result = RecordedActivity[EncodedBytes]._from_raw(
                rebind_var[_RawActivity[_ErasedIdentity, EncodedBytes]](
                    raw.take()
                )
            )
        except issue:
            return .failure(
                _conversion_failure[ClusterWorkflowError[R.Engine.Error]](issue)
            )
    return .success(WorkflowReply(_ReplyActivity(result^)))


def _signal_reply[
    R: HasMemory & HasWorkflowEngine
](
    var raw: Optional[_RawSignal[R.Engine.Key, R.Engine.Bytes]], waiting: Bool
) -> Exit[WorkflowReply, ClusterWorkflowError[R.Engine.Error]]:
    var result: Optional[RecordedSignal[EncodedBytes]] = None
    if raw:
        try:
            result = RecordedSignal[EncodedBytes]._from_raw(
                rebind_var[_RawSignal[_ErasedIdentity, EncodedBytes]](
                    raw.take()
                )
            )
        except issue:
            return .failure(
                _conversion_failure[ClusterWorkflowError[R.Engine.Error]](issue)
            )
    if waiting:
        return .success(
            WorkflowReply(_ReplySignalWait(SignalWait[EncodedBytes](result^)))
        )
    return .success(WorkflowReply(_ReplySignal(result^)))


def _compensation_reply[
    R: HasMemory & HasWorkflowEngine
](var raw: _RawCompensation[R.Engine.Key, R.Engine.Bytes]) -> Exit[
    WorkflowReply, ClusterWorkflowError[R.Engine.Error]
]:
    try:
        return .success(
            WorkflowReply(
                _ReplyCompensation(
                    Compensation._from_raw(
                        rebind_var[
                            _RawCompensation[_ErasedIdentity, EncodedBytes]
                        ](raw^)
                    )
                )
            )
        )
    except issue:
        return .failure(
            _conversion_failure[ClusterWorkflowError[R.Engine.Error]](issue)
        )


def _race_reply[
    R: HasMemory & HasWorkflowEngine
](var raw: Optional[_RawRace[R.Engine.Key]]) -> Exit[
    WorkflowReply, ClusterWorkflowError[R.Engine.Error]
]:
    var result: Optional[Race] = None
    if raw:
        try:
            result = Race._from_raw(
                rebind_var[_RawRace[_ErasedIdentity]](raw.take())
            )
        except issue:
            return .failure(
                _conversion_failure[ClusterWorkflowError[R.Engine.Error]](issue)
            )
    return .success(WorkflowReply(_ReplyRace(result^)))


@fieldwise_init
struct _CommandInput(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var command: Optional[WorkflowCommand]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[WorkflowCommand]()


@fieldwise_init
struct _Dispatch[R: HasMemory & HasWorkflowEngine & HasWorkflowReplyStorage](
    Movable
):
    var input: SharedSlot[_CommandInput]
    var construction: EffectConstruction[
        ClusterWorkflowError[Self.R.Engine.Error], Self.R
    ]


def _dispatch[
    R: HasMemory & HasWorkflowEngine & HasWorkflowReplyStorage
](capture: _Dispatch[R], mut env: R) -> Exit[
    WorkflowReply, ClusterWorkflowError[R.Engine.Error]
]:
    comptime Error = ClusterWorkflowError[R.Engine.Error]
    comptime assert (
        R.Engine.Key == _ErasedIdentity and R.Engine.Bytes == EncodedBytes
    ), "workflow proxy preserves canonical workflow identity and encoded bytes"
    var command: Optional[WorkflowCommand] = None
    var pointer = capture.input._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].command:
            command = pointer[].command.take()
    if not command:
        return .failure(.expected(Error.input_consumed()))
    var selected = command.take()
    var reservation: Optional[Reservation[Snapshot]] = None
    if (
        selected._arm.isa[WorkflowStart]()
        or selected._arm.isa[WorkflowResume]()
        or selected._arm.isa[WorkflowTransition]()
        or selected._arm.isa[WorkflowDeadline]()
        or selected._arm.isa[WorkflowWakeDue]()
        or selected._arm.isa[WorkflowInspect]()
        or selected._arm.isa[WorkflowComplete]()
    ):
        try:
            reservation = env.workflow_reply_storage().reserve[Snapshot]()
        except error:
            return .failure(.expected(Error.memory(error)))
    var arms = selected^.into_parts()
    if arms.isa[WorkflowStart]():
        var payload = arms^.unwrap[WorkflowStart]()
        var handle, input = payload^.into_parts()
        var raw: _RawSnapshot[R.Engine.Key, R.Engine.Bytes]
        try:
            raw = env.workflow_engine().start_snapshot_now(
                rebind_var[_RawHandle[R.Engine.Key]](handle^._erase()),
                rebind_var[R.Engine.Bytes](input^),
                capture.construction.memory(),
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return _snapshot_reply[R](
            Optional(raw^), reservation^, capture.construction.memory()
        )
    if arms.isa[WorkflowActivityCommand]():
        var payload = arms^.unwrap[WorkflowActivityCommand]()
        var run, record = payload^.into_parts()
        var encoded: _RawActivity[_ErasedIdentity, EncodedBytes]
        try:
            encoded = record^._erase()
        except issue:
            return .failure(_conversion_failure[Error](issue))
        try:
            _ = env.workflow_engine().record_activity_now(
                _run[R](run^),
                rebind_var[_RawActivity[R.Engine.Key, R.Engine.Bytes]](
                    encoded^
                ),
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return .success(WorkflowReply(_ReplyAccepted()))
    if arms.isa[WorkflowChild]():
        var payload = arms^.unwrap[WorkflowChild]()
        var parent, record = payload^.into_parts()
        try:
            _ = env.workflow_engine().link_child_now(
                _run[R](parent^),
                rebind_var[_RawChild[R.Engine.Key, R.Engine.Bytes]](
                    record^._erase()
                ),
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return .success(WorkflowReply(_ReplyAccepted()))
    if arms.isa[WorkflowWaitChild]():
        var payload = arms^.unwrap[WorkflowWaitChild]()
        var parent, child = payload^.into_parts()
        var raw: ChildWait[ChildTerminal[R.Engine.Bytes]]
        try:
            raw = env.workflow_engine().wait_child_now(
                _run[R](parent^), _run[R](child^)
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return .success(
            WorkflowReply(
                _ReplyChildWait(
                    rebind_var[ChildWait[ChildTerminal[EncodedBytes]]](raw^)
                )
            )
        )
    if arms.isa[WorkflowInspectActivity]():
        var payload = arms^.unwrap[WorkflowInspectActivity]()
        var run, activity, attempt = payload^.into_parts()
        var raw: Optional[_RawActivity[R.Engine.Key, R.Engine.Bytes]]
        try:
            raw = env.workflow_engine().inspect_activity_now(
                _run[R](run^), _activity[R](activity^), Int(attempt.value())
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return _activity_reply[R](raw^)
    if arms.isa[WorkflowSignal]():
        var payload = arms^.unwrap[WorkflowSignal]()
        var run, record = payload^.into_parts()
        try:
            _ = env.workflow_engine().deliver_signal_now(
                _run[R](run^),
                rebind_var[_RawSignal[R.Engine.Key, R.Engine.Bytes]](
                    record^._erase()
                ),
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return .success(WorkflowReply(_ReplyAccepted()))
    if arms.isa[WorkflowInspectSignal]():
        var payload = arms^.unwrap[WorkflowInspectSignal]()
        var run, signal, version = payload^.into_parts()
        var raw: Optional[_RawSignal[R.Engine.Key, R.Engine.Bytes]]
        try:
            raw = env.workflow_engine().inspect_signal_now(
                _run[R](run^), _signal[R](signal^), Int(version.value())
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return _signal_reply[R](raw^, False)
    if arms.isa[WorkflowWaitSignal]():
        var payload = arms^.unwrap[WorkflowWaitSignal]()
        var run, signal, version = payload^.into_parts()
        var raw: Optional[_RawSignal[R.Engine.Key, R.Engine.Bytes]]
        try:
            raw = env.workflow_engine().wait_signal_now(
                _run[R](run^), _signal[R](signal^), Int(version.value())
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return _signal_reply[R](raw^, True)
    if arms.isa[WorkflowResume]():
        var payload = arms^.unwrap[WorkflowResume]()
        var run, checkpoint = payload^.into_parts()
        var raw: Optional[_RawSnapshot[R.Engine.Key, R.Engine.Bytes]]
        var raw_checkpoint: Optional[_RawCheckpoint] = None
        if checkpoint:
            raw_checkpoint = checkpoint.value()._erase()
        try:
            raw = env.workflow_engine().resume_now(
                _run[R](run^), raw_checkpoint, capture.construction.memory()
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return _snapshot_reply[R](
            raw^, reservation^, capture.construction.memory()
        )
    if arms.isa[WorkflowTransition]():
        var payload = arms^.unwrap[WorkflowTransition]()
        var run, expected, next = payload^.into_parts()
        var raw: _RawSnapshot[R.Engine.Key, R.Engine.Bytes]
        var raw_expected, expected_outcome = expected^.into_raw_parts()
        try:
            raw = env.workflow_engine().transition_snapshot_checked_now(
                _run[R](run^),
                raw_expected,
                rebind_var[Optional[EncodedWorkflowOutcome[R.Engine.Bytes]]](
                    expected_outcome^
                ),
                next._raw_code(),
                capture.construction.memory(),
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return _snapshot_reply[R](
            Optional(raw^), reservation^, capture.construction.memory()
        )
    if arms.isa[WorkflowCancel]():
        var payload = arms^.unwrap[WorkflowCancel]()
        var run = payload^.into_parts()
        var decision: Int
        try:
            decision = env.workflow_engine().cancel_now(_run[R](run^), False)
        except error:
            return .failure(.expected(Error.engine(error^)))
        return .success(WorkflowReply(_ReplyCancellation(decision)))
    if arms.isa[WorkflowForceInterrupt]():
        var payload = arms^.unwrap[WorkflowForceInterrupt]()
        var run = payload^.into_parts()
        var decision: Int
        try:
            decision = env.workflow_engine().cancel_now(_run[R](run^), True)
        except error:
            return .failure(.expected(Error.engine(error^)))
        return .success(WorkflowReply(_ReplyCancellation(decision)))
    if arms.isa[WorkflowDeadline]():
        var payload = arms^.unwrap[WorkflowDeadline]()
        var run, deadline = payload^.into_parts()
        var raw: _RawSnapshot[R.Engine.Key, R.Engine.Bytes]
        try:
            raw = env.workflow_engine().set_deadline_now(
                _run[R](run^),
                rebind_var[_RawDeadline[R.Engine.Key]](deadline^._erase()),
                capture.construction.memory(),
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return _snapshot_reply[R](
            Optional(raw^), reservation^, capture.construction.memory()
        )
    if arms.isa[WorkflowClearDeadline]():
        var payload = arms^.unwrap[WorkflowClearDeadline]()
        var run, expected = payload^.into_parts()
        var raw: _RawClear[R.Engine.Key, R.Engine.Bytes]
        try:
            raw = env.workflow_engine().clear_deadline_now(
                _run[R](run^),
                rebind_var[_RawDeadline[R.Engine.Key]](expected^._erase()),
                capture.construction.memory(),
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        try:
            return .success(
                WorkflowReply(
                    _ReplyDeadlineClear(
                        DeadlineClear[EncodedBytes].project(
                            rebind_var[
                                _RawClear[_ErasedIdentity, EncodedBytes]
                            ](raw^),
                            capture.construction.memory(),
                        )
                    )
                )
            )
        except issue:
            if issue.isa[MemoryError]():
                return .failure(
                    .expected(Error.memory(issue^.unwrap[MemoryError]()))
                )
            return .failure(
                _conversion_failure[Error](issue^.unwrap[WorkflowError]())
            )
    if arms.isa[WorkflowWaitDeadline]():
        var payload = arms^.unwrap[WorkflowWaitDeadline]()
        var run, deadline, now = payload^.into_parts()
        var raw: DeadlineWait
        try:
            raw = env.workflow_engine().wait_deadline_now(
                _run[R](run^),
                rebind_var[_RawDeadline[R.Engine.Key]](deadline^._erase()),
                now,
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return .success(WorkflowReply(_ReplyDeadlineWait(raw)))
    if arms.isa[WorkflowWakeDue]():
        var payload = arms^.unwrap[WorkflowWakeDue]()
        var run, expected, now = payload^.into_parts()
        var raw: _RawWake[R.Engine.Key, R.Engine.Bytes]
        try:
            raw = env.workflow_engine().wake_deadline_now(
                _run[R](run^),
                rebind_var[_RawDeadline[R.Engine.Key]](expected^._erase()),
                now,
                capture.construction.memory(),
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        var _, snapshot = raw^.into_parts()
        return _snapshot_reply[R](
            Optional(snapshot^), reservation^, capture.construction.memory()
        )
    if arms.isa[WorkflowRegisterCompensation]():
        var payload = arms^.unwrap[WorkflowRegisterCompensation]()
        var run, identity, order = payload^.into_parts()
        var raw: _RawCompensation[R.Engine.Key, R.Engine.Bytes]
        try:
            raw = env.workflow_engine().register_compensation_now(
                _run[R](run^), _compensation[R](identity^), Int(order.value())
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return _compensation_reply[R](raw^)
    if arms.isa[WorkflowFinishCompensation]():
        var payload = arms^.unwrap[WorkflowFinishCompensation]()
        var run, identity, outcome = payload^.into_parts()
        var raw: _RawCompensation[R.Engine.Key, R.Engine.Bytes]
        try:
            raw = env.workflow_engine().finish_compensation_now(
                _run[R](run^),
                _compensation[R](identity^),
                rebind_var[EncodedWorkflowOutcome[R.Engine.Bytes]](outcome^),
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return _compensation_reply[R](raw^)
    if arms.isa[WorkflowPendingCompensations]():
        var payload = arms^.unwrap[WorkflowPendingCompensations]()
        var run = payload^.into_parts()
        var raw: PreparedValues[_RawCompensation[R.Engine.Key, R.Engine.Bytes]]
        try:
            raw = env.workflow_engine().pending_compensations_now(
                _run[R](run^), capture.construction.memory()
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        var result: PreparedValues[Compensation]
        try:
            result = PreparedValues[Compensation](
                capture.construction.memory(), len(raw)
            )
        except error:
            return .failure(.expected(Error.memory(error)))
        while case .some(var record) = raw.pop_front():
            try:
                result._unsafe_append_reserved(
                    Compensation._from_raw(
                        rebind_var[
                            _RawCompensation[_ErasedIdentity, EncodedBytes]
                        ](record^)
                    )
                )
            except issue:
                return .failure(_conversion_failure[Error](issue))
        return .success(WorkflowReply(_ReplyCompensations(result^)))
    if arms.isa[WorkflowInspectRace]():
        var payload = arms^.unwrap[WorkflowInspectRace]()
        var run, identity = payload^.into_parts()
        var raw: Optional[_RawRace[R.Engine.Key]]
        try:
            raw = env.workflow_engine().inspect_race_now(
                _run[R](run^), _race[R](identity^)
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return _race_reply[R](raw^)
    if arms.isa[WorkflowRecordRace]():
        var payload = arms^.unwrap[WorkflowRecordRace]()
        var run, record = payload^.into_parts()
        var raw: _RawRace[R.Engine.Key]
        try:
            raw = env.workflow_engine().record_race_now(
                _run[R](run^),
                rebind_var[_RawRace[R.Engine.Key]](record^._erase()),
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return _race_reply[R](Optional(raw^))
    if arms.isa[WorkflowInspect]():
        var payload = arms^.unwrap[WorkflowInspect]()
        var run = payload^.into_parts()
        var raw: Optional[_RawSnapshot[R.Engine.Key, R.Engine.Bytes]]
        try:
            raw = env.workflow_engine().read_snapshot_now(
                _run[R](run^), capture.construction.memory()
            )
        except error:
            return .failure(.expected(Error.engine(error^)))
        return _snapshot_reply[R](
            raw^, reservation^, capture.construction.memory()
        )
    var payload = arms^.unwrap[WorkflowComplete]()
    var run, outcome = payload^.into_parts()
    var raw: _RawSnapshot[R.Engine.Key, R.Engine.Bytes]
    try:
        raw = env.workflow_engine().complete_snapshot_now(
            _run[R](run^),
            rebind_var[EncodedWorkflowOutcome[R.Engine.Bytes]](outcome^),
            capture.construction.memory(),
        )
    except error:
        return .failure(.expected(Error.engine(error^)))
    return _snapshot_reply[R](
        Optional(raw^), reservation^, capture.construction.memory()
    )


def dispatch[
    R: HasMemory & HasWorkflowEngine & HasWorkflowReplyStorage
](
    var command: WorkflowCommand,
    construction: EffectConstruction[ClusterWorkflowError[R.Engine.Error], R],
) -> Effect[WorkflowReply, ClusterWorkflowError[R.Engine.Error], R]:
    try:
        var input = construction.capture(
            _CommandInput(BlockingSpinLock(), Optional(command^))
        )
        var capture = _Dispatch[R](input^, construction.try_clone())
        return Effect[
            WorkflowReply, ClusterWorkflowError[R.Engine.Error], R
        ].leaf_reason_with_storage[_Dispatch[R], _dispatch[R]](
            construction, capture^
        )
    except error:
        return .construction_refused(construction, error^)


def dispatch_inspect[
    R: HasMemory & HasWorkflowEngine & HasWorkflowReplyStorage
](
    var command: WorkflowInspect,
    construction: EffectConstruction[ClusterWorkflowError[R.Engine.Error], R],
) -> Effect[WorkflowReply, ClusterWorkflowError[R.Engine.Error], R]:
    return dispatch[R](WorkflowCommand(command^), construction)


struct ClusterWorkflowEngine:
    @staticmethod
    def dispatch[
        R: HasMemory & HasWorkflowEngine & HasWorkflowReplyStorage
    ](
        var command: WorkflowCommand,
        construction: EffectConstruction[
            ClusterWorkflowError[R.Engine.Error], R
        ],
    ) -> Effect[WorkflowReply, ClusterWorkflowError[R.Engine.Error], R]:
        return dispatch[R](command^, construction)


from ..rpc.typed_operation import RpcOperation
from ..rpc.typed_handler import RpcHandler


@fieldwise_init
struct _WorkflowCall[
    R: HasMemory & HasWorkflowEngine & HasWorkflowReplyStorage
](
    Movable,
    def(
        var WorkflowCommand,
    ) -> Effect[WorkflowReply, ClusterWorkflowError[R.Engine.Error], R],
):
    var construction: EffectConstruction[
        ClusterWorkflowError[Self.R.Engine.Error], Self.R
    ]

    def __call__(
        self, var command: WorkflowCommand
    ) -> Effect[
        WorkflowReply, ClusterWorkflowError[Self.R.Engine.Error], Self.R
    ]:
        return dispatch[Self.R](command^, self.construction)


__extension ClusterWorkflowEngine:
    @staticmethod
    def handler[
        R: HasMemory & HasWorkflowEngine & HasWorkflowReplyStorage
    ](
        var operation: RpcOperation[
            WorkflowCommand, WorkflowReply, ClusterWorkflowError[R.Engine.Error]
        ],
        construction: EffectConstruction[
            ClusterWorkflowError[R.Engine.Error], R
        ],
    ) raises MemoryError -> RpcHandler[
        WorkflowCommand, WorkflowReply, ClusterWorkflowError[R.Engine.Error], R
    ]:
        return RpcHandler[
            WorkflowCommand,
            WorkflowReply,
            ClusterWorkflowError[R.Engine.Error],
            R,
        ].new(
            operation^,
            _WorkflowCall[R](construction.try_clone()),
            construction.memory(),
        )


from ..cluster.typed import ClusterAddress


@fieldwise_init
struct _AddressMatch[origin: ImmOrigin](Movable, def(WorkflowRunId) -> Bool):
    var bytes: Span[mut=False, UInt8, Self.origin]

    def __call__(self, run: WorkflowRunId) -> Bool:
        var expected = run.as_bytes()
        if len(self.bytes) != len(expected):
            return False
        for index in range(len(expected)):
            if self.bytes[index] != expected[index]:
                return False
        return True


__extension ClusterWorkflowEngine:
    @staticmethod
    def accepts(address: ClusterAddress, command: WorkflowCommand) -> Bool:
        var bytes = address.entity.as_bytes()
        var predicate = _AddressMatch[origin_of(address.entity)](bytes)
        return command.with_run[Bool, type_of(predicate)](predicate)


from ..cluster.entity_dispatcher import (
    EntityDispatcher,
    EntityRegistrationError,
    EntityDispatchError,
)
from ..cluster.identity import ClusterEntityType
from ..rpc.wire import RpcEnvelopePolicy


__extension ClusterWorkflowEngine:
    @staticmethod
    def register[
        R: HasMemory & HasWorkflowEngine & HasWorkflowReplyStorage
    ](
        mut dispatcher: EntityDispatcher[R],
        entity_type: ClusterEntityType,
        var operation: RpcOperation[
            WorkflowCommand, WorkflowReply, ClusterWorkflowError[R.Engine.Error]
        ],
        construction: EffectConstruction[
            ClusterWorkflowError[R.Engine.Error], R
        ],
    ) raises MemoryError -> Outcome[NoneType, EntityRegistrationError]:
        var handler = Self.handler[R](operation^, construction)
        return dispatcher.register_addressed(entity_type, handler, Self.accepts)

    @staticmethod
    def dispatcher[
        R: HasMemory & HasWorkflowEngine & HasWorkflowReplyStorage
    ](
        policy: RpcEnvelopePolicy,
        entity_type: ClusterEntityType,
        var operation: RpcOperation[
            WorkflowCommand, WorkflowReply, ClusterWorkflowError[R.Engine.Error]
        ],
        construction: EffectConstruction[
            ClusterWorkflowError[R.Engine.Error], R
        ],
        dispatch_construction: EffectConstruction[EntityDispatchError, R],
    ) raises MemoryError -> Outcome[
        EntityDispatcher[R], EntityRegistrationError
    ]:
        var dispatcher = EntityDispatcher[R].new(policy, dispatch_construction)
        var registered = Self.register[R](
            dispatcher, entity_type, operation^, construction
        )
        try:
            _ = registered^.take()
        except error:
            return .failure(error^)
        return .success(dispatcher^)


from ..cluster.entity_proxy import EntityProxy
from ..cluster.client_types import ClusterClientError, ClusterPoll
from ..cluster.identity import ClusterRequestId, ClusterObserverId
from ..cluster.types import (
    HasClusterMessageStore,
    MessageAcceptance,
    StoreMutation,
    AcceptancePolicy,
)
from ..rpc.definition import RpcCallId


@fieldwise_init
struct _EntityIdentityMismatch(Movable):
    pass


@fieldwise_init
struct _ClusterFailure[B: Movable & Deinitable](Movable):
    var error: ClusterClientError[Self.B]


struct WorkflowProxyError[Backend: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[_EntityIdentityMismatch, _ClusterFailure[Self.Backend]]

    def __init__(
        out self,
        var arm: Variant[
            _EntityIdentityMismatch, _ClusterFailure[Self.Backend]
        ],
    ):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Backend]()

    @staticmethod
    def entity_identity_mismatch() -> Self:
        return Self(_EntityIdentityMismatch())

    @staticmethod
    def cluster(var error: ClusterClientError[Self.Backend]) -> Self:
        return Self(_ClusterFailure[Self.Backend](error^))

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        return Self.cluster(ClusterClientError[Self.Backend].from_memory(error))

    def is_entity_identity_mismatch(self) -> Bool:
        return self._arm.isa[_EntityIdentityMismatch]()

    def is_cluster(self) -> Bool:
        return self._arm.isa[_ClusterFailure[Self.Backend]]()

    def cluster_error(
        self,
    ) -> ref[self._arm[_ClusterFailure[Self.Backend]].error] ClusterClientError[
        Self.Backend
    ]:
        return self._arm[_ClusterFailure[Self.Backend]].error


def _proxy_error[
    B: Movable & Deinitable
](unused: NoneType, var error: ClusterClientError[B]) -> WorkflowProxyError[B]:
    return .cluster(error^)


@fieldwise_init
struct WorkflowProxy[
    DomainError: Movable & Deinitable, Backend: Movable & Deinitable
](Movable):
    comptime Error = WorkflowProxyError[Self.Backend]
    comptime ClientError = ClusterClientError[Self.Backend]
    var _entity: EntityProxy[
        WorkflowCommand, WorkflowReply, Self.DomainError, Self.Backend
    ]

    @staticmethod
    def new(
        var entity: EntityProxy[
            WorkflowCommand, WorkflowReply, Self.DomainError, Self.Backend
        ]
    ) -> Self:
        return Self(entity^)

    def submit[
        R: HasMemory & HasClusterMessageStore
    ](
        self,
        construction: EffectConstruction[Self.Error, R],
        client_construction: EffectConstruction[Self.ClientError, R],
        var request: ClusterRequestId,
        var command: WorkflowCommand,
        var call: RpcCallId,
        accepted_at: UtcMillis,
        acceptance: AcceptancePolicy,
    ) -> Effect[MessageAcceptance, Self.Error, R] where (
        R.Store.Error == Self.Backend
    ):
        if not ClusterWorkflowEngine.accepts(self._entity.address(), command):
            return .from_result_once_with_storage(
                construction, .failure(Self.Error.entity_identity_mismatch())
            )
        var program = self._entity.submit[R](
            client_construction,
            request^,
            command^,
            call^,
            accepted_at,
            acceptance,
        )
        return program^.map_error_with_storage[
            NoneType, Self.Error, _proxy_error[Self.Backend]
        ](construction, None)

    def poll[
        R: HasMemory & HasClusterMessageStore
    ](
        self,
        construction: EffectConstruction[Self.Error, R],
        client_construction: EffectConstruction[Self.ClientError, R],
        var request: ClusterRequestId,
        var observer: ClusterObserverId,
        var call: RpcCallId,
    ) -> Effect[
        ClusterPoll[WorkflowReply, Self.DomainError], Self.Error, R
    ] where (
        R.Store.Error == Self.Backend
    ):
        var program = self._entity.poll[R](
            client_construction, request^, observer^, call^
        )
        return program^.map_error_with_storage[
            NoneType, Self.Error, _proxy_error[Self.Backend]
        ](construction, None)

    def acknowledge_reply[
        R: HasMemory & HasClusterMessageStore
    ](
        self,
        construction: EffectConstruction[Self.Error, R],
        client_construction: EffectConstruction[Self.ClientError, R],
        var request: ClusterRequestId,
        var observer: ClusterObserverId,
    ) -> Effect[StoreMutation, Self.Error, R] where (
        R.Store.Error == Self.Backend
    ):
        var program = self._entity.acknowledge_reply[R](
            client_construction, request^, observer^
        )
        return program^.map_error_with_storage[
            NoneType, Self.Error, _proxy_error[Self.Backend]
        ](construction, None)


# Compatibility spellings refer to the same canonical storage/command types.
# Checked public records retain their own role-specific identity and conversions.
comptime WorkflowActivity = WorkflowActivityCommand
