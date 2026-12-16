"""Cold deadline coordination through the selected engine and UTC clock."""
from std.utils import Variant
from std.builtin.rebind import rebind_var
from ..core.computation import Effect, Exit
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ..core.identity import _ErasedIdentity
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import HasMemory, PreparedMemory, MemoryError
from ..memory.buffer import PreparedValues
from ..time.duration import HasWallClock, UtcMillis
from .types import (
    HasWorkflowEngine,
    WorkflowError,
    DeadlineWait,
    StoredRecordedDeadline as _Deadline,
    StoredDeadlineClear as _RawClear,
    StoredDeadlineWake as _RawWake,
)
from .identity import WorkflowRunId
from .wait import RecordedDeadline
from .typed import _check, _raw_run, _conversion_failure
from .snapshot import WorkflowSnapshot
from .history import StoredWorkflowSnapshot as _RawSnapshot
from .deadlines import DeadlineClear, DeadlineWake


@fieldwise_init
struct _Engine[E: Movable & Deinitable](Movable):
    var error: Self.E

    def take(deinit self) -> Self.E:
        return self.error^


@fieldwise_init
struct _Clock[E: Movable & Deinitable](Movable):
    var error: Self.E

    def take(deinit self) -> Self.E:
        return self.error^


struct DurableClockError[EE: Movable & Deinitable, CE: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[_Engine[Self.EE], _Clock[Self.CE]]

    def __init__(
        out self, *, var arm: Variant[_Engine[Self.EE], _Clock[Self.CE]]
    ):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.EE]()
        require_owned_capture[Self.CE]()

    @staticmethod
    def engine(var error: Self.EE) -> Self:
        return Self(
            arm=Variant[_Engine[Self.EE], _Clock[Self.CE]](_Engine(error^))
        )

    @staticmethod
    def clock(var error: Self.CE) -> Self:
        return Self(
            arm=Variant[_Engine[Self.EE], _Clock[Self.CE]](_Clock(error^))
        )

    def is_engine(self) -> Bool:
        return self._arm.isa[_Engine[Self.EE]]()

    def is_clock(self) -> Bool:
        return self._arm.isa[_Clock[Self.CE]]()

    def take_engine(deinit self) raises Self -> Self.EE:
        if not self.is_engine():
            raise self^
        return self._arm^.unwrap[_Engine[Self.EE]]().take()

    def take_clock(deinit self) raises Self -> Self.CE:
        if not self.is_clock():
            raise self^
        return self._arm^.unwrap[_Clock[Self.CE]]().take()


comptime DurableClockEffect[
    A: Movable & Deinitable, R: HasMemory & HasWorkflowEngine & HasWallClock
] = Effect[A, DurableClockError[R.Engine.Error, R.WallClockType.Failure], R]


def _memory[
    R: HasMemory & HasWorkflowEngine & HasWallClock,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](error: MemoryError) -> DurableClockError[
    R.Engine.Error, R.WallClockType.Failure
]:
    return DurableClockError[R.Engine.Error, R.WallClockType.Failure].engine(
        on_memory(error)
    )


def _arguments[
    R: HasMemory & HasWorkflowEngine
](capture: Tuple[WorkflowRunId, RecordedDeadline]) raises MemoryError -> Tuple[
    R.Engine.Key, _Deadline[R.Engine.Key]
]:
    _check[R]()
    var run = capture[0].try_clone()
    var deadline = capture[1].try_clone()
    return _raw_run[R](run^), rebind_var[_Deadline[R.Engine.Key]](
        deadline^._erase()
    )


def _wait[
    R: HasMemory & HasWorkflowEngine & HasWallClock,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](capture: Tuple[WorkflowRunId, RecordedDeadline], mut env: R) -> Outcome[
    DeadlineWait, DurableClockError[R.Engine.Error, R.WallClockType.Failure]
]:
    comptime Error = DurableClockError[R.Engine.Error, R.WallClockType.Failure]
    var now: UtcMillis
    try:
        now = env.wall_clock().now().take()
    except error:
        return .failure(Error.clock(error^))
    var run: R.Engine.Key
    var deadline: _Deadline[R.Engine.Key]
    try:
        run, deadline = _arguments[R](capture)
    except error:
        return .failure(Error.engine(on_memory(error)))
    try:
        return .success(
            env.workflow_engine().wait_deadline_now(run, deadline, now)
        )
    except error:
        return .failure(Error.engine(error^))


def _projection_error[
    E: Movable & Deinitable, on_memory: def(MemoryError) thin -> E
](var error: Variant[WorkflowError, MemoryError]) -> FailureReason[E]:
    if error.isa[MemoryError]():
        return .expected(on_memory(error^.unwrap[MemoryError]()))
    return _conversion_failure[E](error^.unwrap[WorkflowError]())


def _schedule[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](capture: Tuple[WorkflowRunId, RecordedDeadline], mut env: R) -> Exit[
    WorkflowSnapshot[R.Engine.Bytes], R.Engine.Error
]:
    var run: R.Engine.Key
    var deadline: _Deadline[R.Engine.Key]
    try:
        run, deadline = _arguments[R](capture)
    except error:
        return .failure(.expected(on_memory(error)))
    var raw: _RawSnapshot[R.Engine.Key, R.Engine.Bytes]
    try:
        raw = env.workflow_engine().set_deadline_now(
            run, deadline, env.memory()
        )
    except error:
        return .failure(.expected(error^))
    try:
        return .success(
            WorkflowSnapshot[R.Engine.Bytes].project(
                rebind_var[_RawSnapshot[_ErasedIdentity, R.Engine.Bytes]](raw^),
                env.memory(),
            )
        )
    except error:
        return .failure(_projection_error[R.Engine.Error, on_memory](error^))


def _clear[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](capture: Tuple[WorkflowRunId, RecordedDeadline], mut env: R) -> Exit[
    DeadlineClear[R.Engine.Bytes], R.Engine.Error
]:
    var run: R.Engine.Key
    var deadline: _Deadline[R.Engine.Key]
    try:
        run, deadline = _arguments[R](capture)
    except error:
        return .failure(.expected(on_memory(error)))
    var raw: _RawClear[R.Engine.Key, R.Engine.Bytes]
    try:
        raw = env.workflow_engine().clear_deadline_now(
            run, deadline, env.memory()
        )
    except error:
        return .failure(.expected(error^))
    try:
        return .success(
            DeadlineClear[R.Engine.Bytes].project(
                rebind_var[_RawClear[_ErasedIdentity, R.Engine.Bytes]](raw^),
                env.memory(),
            )
        )
    except error:
        return .failure(_projection_error[R.Engine.Error, on_memory](error^))


def _wake_one[
    R: HasMemory & HasWorkflowEngine & HasWallClock,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](capture: Tuple[WorkflowRunId, RecordedDeadline], mut env: R) -> Exit[
    DeadlineWake[R.Engine.Bytes],
    DurableClockError[R.Engine.Error, R.WallClockType.Failure],
]:
    comptime Error = DurableClockError[R.Engine.Error, R.WallClockType.Failure]
    var now: UtcMillis
    try:
        now = env.wall_clock().now().take()
    except error:
        return .failure(.expected(Error.clock(error^)))
    var run: R.Engine.Key
    var deadline: _Deadline[R.Engine.Key]
    try:
        run, deadline = _arguments[R](capture)
    except error:
        return .failure(.expected(Error.engine(on_memory(error))))
    var raw: _RawWake[R.Engine.Key, R.Engine.Bytes]
    try:
        raw = env.workflow_engine().wake_deadline_now(
            run, deadline, now, env.memory()
        )
    except error:
        return .failure(.expected(Error.engine(error^)))
    try:
        return .success(
            DeadlineWake[R.Engine.Bytes].project(
                rebind_var[_RawWake[_ErasedIdentity, R.Engine.Bytes]](raw^),
                env.memory(),
            )
        )
    except error:
        if error.isa[MemoryError]():
            return .failure(
                .expected(Error.engine(on_memory(error^.unwrap[MemoryError]())))
            )
        return .failure(
            _conversion_failure[Error](error^.unwrap[WorkflowError]())
        )


def _wake_due[
    R: HasMemory & HasWorkflowEngine & HasWallClock,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](unused: NoneType, mut env: R) -> Exit[
    PreparedValues[WorkflowRunId],
    DurableClockError[R.Engine.Error, R.WallClockType.Failure],
]:
    _check[R]()
    comptime Error = DurableClockError[R.Engine.Error, R.WallClockType.Failure]
    var now: UtcMillis
    try:
        now = env.wall_clock().now().take()
    except error:
        return .failure(FailureReason[Error].expected(Error.clock(error^)))
    var keys: PreparedValues[R.Engine.Key]
    try:
        keys = env.workflow_engine().wake_due_now(now, env.memory())
    except error:
        return .failure(FailureReason[Error].expected(Error.engine(error^)))
    var output: PreparedValues[WorkflowRunId]
    try:
        output = PreparedValues[WorkflowRunId](env.memory(), len(keys))
    except error:
        return .failure(
            FailureReason[Error].expected(Error.engine(on_memory(error)))
        )
    while len(keys):
        var raw = keys.pop_front()
        # _check proves the erased provider carrier, and into_stable validates
        # the run tag before transferring its exact immutable byte owner.
        var erased = rebind_var[_ErasedIdentity](raw.take())
        var run: WorkflowRunId
        try:
            run = erased^.into_stable[WorkflowRunId.RoleType, 1]()
        except error:
            return .failure(
                FailureReason[Error].defected(
                    Defect.library(
                        LibraryDefect.MissingInterpreterOutcome, code=error.code
                    )
                )
            )
        output._unsafe_append_reserved(run^)
    return .success(output^)


struct DurableClock:
    @staticmethod
    def wait_until[
        R: HasMemory & HasWorkflowEngine & HasWallClock,
        on_memory: def(MemoryError) thin -> R.Engine.Error,
    ](
        var run: WorkflowRunId,
        var deadline: RecordedDeadline,
        mut construction: PreparedMemory,
    ) -> DurableClockEffect[DeadlineWait, R]:
        return DurableClockEffect[DeadlineWait, R].leaf[
            Tuple[WorkflowRunId, RecordedDeadline],
            _wait[R, on_memory],
            _memory[R, on_memory],
        ]((run^, deadline^), construction)

    @staticmethod
    def schedule[
        R: HasMemory & HasWorkflowEngine,
        on_memory: def(MemoryError) thin -> R.Engine.Error,
    ](
        var run: WorkflowRunId,
        var deadline: RecordedDeadline,
        mut construction: PreparedMemory,
    ) -> Effect[WorkflowSnapshot[R.Engine.Bytes], R.Engine.Error, R]:
        return Effect[
            WorkflowSnapshot[R.Engine.Bytes], R.Engine.Error, R
        ].leaf_reason[
            Tuple[WorkflowRunId, RecordedDeadline],
            _schedule[R, on_memory],
            on_memory,
        ](
            (run^, deadline^), construction
        )

    @staticmethod
    def clear[
        R: HasMemory & HasWorkflowEngine,
        on_memory: def(MemoryError) thin -> R.Engine.Error,
    ](
        var run: WorkflowRunId,
        var expected: RecordedDeadline,
        mut construction: PreparedMemory,
    ) -> Effect[DeadlineClear[R.Engine.Bytes], R.Engine.Error, R]:
        return Effect[
            DeadlineClear[R.Engine.Bytes], R.Engine.Error, R
        ].leaf_reason[
            Tuple[WorkflowRunId, RecordedDeadline],
            _clear[R, on_memory],
            on_memory,
        ](
            (run^, expected^), construction
        )

    @staticmethod
    def wake_one[
        R: HasMemory & HasWorkflowEngine & HasWallClock,
        on_memory: def(MemoryError) thin -> R.Engine.Error,
    ](
        var run: WorkflowRunId,
        var expected: RecordedDeadline,
        mut construction: PreparedMemory,
    ) -> DurableClockEffect[DeadlineWake[R.Engine.Bytes], R]:
        return DurableClockEffect[DeadlineWake[R.Engine.Bytes], R].leaf_reason[
            Tuple[WorkflowRunId, RecordedDeadline],
            _wake_one[R, on_memory],
            _memory[R, on_memory],
        ]((run^, expected^), construction)

    @staticmethod
    def wake_due[
        R: HasMemory & HasWorkflowEngine & HasWallClock,
        on_memory: def(MemoryError) thin -> R.Engine.Error,
    ](mut construction: PreparedMemory) -> DurableClockEffect[
        PreparedValues[WorkflowRunId], R
    ]:
        return DurableClockEffect[PreparedValues[WorkflowRunId], R].leaf_reason[
            NoneType, _wake_due[R, on_memory], _memory[R, on_memory]
        ](None, construction)
