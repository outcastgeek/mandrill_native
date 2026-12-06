"""Source-named typed Workflow records over checked internal identity erasure."""
from std.builtin.rebind import rebind_var
from std.utils import Variant
from ..core.identity import _ErasedIdentity
from ..core.encoded import EncodedValue
from ..core.computation import Effect, Exit
from ..core.outcome import Outcome, FailureReason, Defect
from ..core.defect import LibraryDefect
from ..memory.storage import PreparedMemory, MemoryError, HasMemory
from .identity import (
    WorkflowRunId,
    WorkflowDefinitionId,
    WorkflowActivityId,
    WorkflowVersion,
    WorkflowSignalId,
)
from .types import (
    WorkflowError,
    HasWorkflowEngine,
    StoredWorkflowCheckpoint as _Checkpoint,
)
from .lifecycle_types import WorkflowStatus, WorkflowCheckpoint
from .wait import (
    WorkflowWait,
    WorkflowWakeReason,
    RecordedDeadline,
    SignalCondition,
)
from .types import (
    StoredWorkflowWait as _Wait,
    StoredWorkflowWakeReason as _Wake,
    StoredRecordedDeadline as _Deadline,
)
from .types import (
    StoredWorkflowHandle as _Handle,
    StoredWorkflowRegistration as _Registration,
    StoredWorkflowHead as _Head,
    StoredRecordedActivity as _Activity,
    EncodedWorkflowOutcome,
)
from .engine import PreparedWorkflowEngine as _Engine


comptime PreparedWorkflowEngine[
    B: EncodedValue, definitions: Int, runs: Int, history: Int
] = _Engine[_ErasedIdentity, B, definitions, runs, history]


@fieldwise_init
struct WorkflowHandle(Movable):
    var run: WorkflowRunId
    var definition: WorkflowDefinitionId
    var version: WorkflowVersion

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.run.try_clone(), self.definition.try_clone(), self.version
        )

    def _erase(deinit self) -> _Handle[_ErasedIdentity]:
        var version = Int(self.version.value())
        return _Handle(
            _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](self.run^),
            _ErasedIdentity.from_text[WorkflowDefinitionId.RoleType, 2](
                self.definition^
            ),
            version,
        )


@fieldwise_init
struct WorkflowRegistration[B: EncodedValue](Movable):
    var id: WorkflowDefinitionId
    var version: WorkflowVersion
    var compatibility: Self.B

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.id.try_clone(),
            self.version,
            self.compatibility.try_clone(),
        )

    @staticmethod
    def _from_raw(
        var value: _Registration[_ErasedIdentity, Self.B]
    ) raises WorkflowError -> Self:
        var identity, version, compatibility = value^.into_parts()
        if version <= 0 or version > Int(UInt32.max):
            raise WorkflowError(WorkflowError.InvalidIdentity)
        var checked = WorkflowVersion(UInt32(version))
        try:
            var typed = identity^.into_text[WorkflowDefinitionId.RoleType, 2]()
            return Self(typed^, checked, compatibility^)
        except error:
            raise WorkflowError(WorkflowError.InvalidIdentity)

    def _erase(deinit self) -> _Registration[_ErasedIdentity, Self.B]:
        var version = Int(self.version.value())
        return _Registration(
            _ErasedIdentity.from_text[WorkflowDefinitionId.RoleType, 2](
                self.id^
            ),
            version,
            self.compatibility^,
        )


def _erase_wait(var value: WorkflowWait) -> _Wait[_ErasedIdentity]:
    var arm = value^.into_arm()
    if arm.isa[SignalCondition]():
        var signal = arm^.unwrap[SignalCondition]()
        var version = Int(signal.version.value())
        return _Wait(
            0,
            _ErasedIdentity.from_stable[WorkflowSignalId.RoleType, 4](
                signal^.into_identity()
            ),
            version,
            0,
        )
    if arm.isa[RecordedDeadline]():
        var deadline = arm^.unwrap[RecordedDeadline]()._erase()
        var identity, at = deadline^.into_parts()
        return _Wait(1, identity^, 0, Int(at.value()))
    return _Wait(
        2,
        _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](
            arm^.unwrap[WorkflowRunId]()
        ),
        0,
        0,
    )


def _erase_wake(
    var value: WorkflowWakeReason, signal_version: Int
) -> _Wake[_ErasedIdentity]:
    var arm = value^.into_arm()
    if arm.isa[WorkflowSignalId]():
        return _Wake(
            0,
            _ErasedIdentity.from_stable[WorkflowSignalId.RoleType, 4](
                arm^.unwrap[WorkflowSignalId]()
            ),
            signal_version,
            0,
        )
    if arm.isa[RecordedDeadline]():
        var deadline = arm^.unwrap[RecordedDeadline]()._erase()
        var identity, at = deadline^.into_parts()
        return _Wake(1, identity^, 0, Int(at.value()))
    if arm.isa[WorkflowRunId]():
        return _Wake(
            2,
            _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](
                arm^.unwrap[WorkflowRunId]()
            ),
            0,
            0,
        )
    return _Wake[_ErasedIdentity](3, None, 0, 0)


@fieldwise_init
struct WorkflowHead[B: EncodedValue](Movable):
    var handle: WorkflowHandle
    var compatibility: Self.B
    var encoded_input: Self.B
    var status: WorkflowStatus[Self.B]
    var execution: UInt64
    var history_revision: UInt64
    var waiting_on: Optional[WorkflowWait]
    var wake_reason: Optional[WorkflowWakeReason]
    var deadline: Optional[RecordedDeadline]

    def checkpoint(self) raises MemoryError -> WorkflowCheckpoint[Self.B]:
        return WorkflowCheckpoint[Self.B](
            self.status.try_clone(), self.execution
        )

    def outcome(
        self,
    ) -> Optional[Pointer[EncodedWorkflowOutcome[Self.B], origin_of(self)]]:
        var selected = self.status.outcome()
        if not selected:
            return None
        return Pointer[EncodedWorkflowOutcome[Self.B], origin_of(self)](
            unsafe_from_address=Int(selected.value())
        )

    def into_parts(
        deinit self,
    ) -> Tuple[
        WorkflowHandle,
        Self.B,
        Self.B,
        WorkflowStatus[Self.B],
        UInt64,
        UInt64,
        Optional[WorkflowWait],
        Optional[WorkflowWakeReason],
        Optional[RecordedDeadline],
    ]:
        return (
            self.handle^,
            self.compatibility^,
            self.encoded_input^,
            self.status^,
            self.execution,
            self.history_revision,
            self.waiting_on^,
            self.wake_reason^,
            self.deadline^,
        )

    def _erase(deinit self) -> _Head[_ErasedIdentity, Self.B]:
        var handle, compatibility, input, status, execution, revision, waiting, wake, deadline = (
            self^.into_parts()
        )
        var version = Int(handle.version.value())
        var code = status._raw_code()
        var outcome = status^.into_outcome()
        var raw_wait: Optional[_Wait[_ErasedIdentity]] = None
        var raw_wake: Optional[_Wake[_ErasedIdentity]] = None
        var raw_deadline: Optional[_Deadline[_ErasedIdentity]] = None
        if waiting:
            raw_wait = _erase_wait(waiting.take())
        if wake:
            raw_wake = _erase_wake(wake.take(), version)
        if deadline:
            raw_deadline = deadline.take()._erase()
        return _Head(
            handle^._erase(),
            compatibility^,
            input^,
            outcome^,
            code,
            execution,
            revision,
            raw_wait^,
            raw_wake^,
            raw_deadline^,
        )

    @staticmethod
    def _from_raw(
        var value: _Head[_ErasedIdentity, Self.B],
    ) raises WorkflowError -> Self:
        var handle, compatibility, input, outcome, status, execution, revision, waiting, wake, deadline = (
            value^.into_parts()
        )
        var run, definition, version = handle^.into_parts()
        if version <= 0 or version > Int(UInt32.max):
            raise WorkflowError(WorkflowError.InvalidIdentity)
        var typed_version = WorkflowVersion(UInt32(version))
        var typed_status = WorkflowStatus[Self.B]._from_raw(status, outcome^)
        var typed_deadline: Optional[RecordedDeadline] = None
        if deadline:
            typed_deadline = RecordedDeadline._from_raw(deadline.take())
        var typed_waiting: Optional[WorkflowWait] = None
        if waiting:
            typed_waiting = WorkflowWait._from_raw(waiting.take())
        var typed_wake: Optional[WorkflowWakeReason] = None
        if wake:
            typed_wake = WorkflowWakeReason._from_raw(wake.take())
        try:
            var typed_run = run^.into_stable[WorkflowRunId.RoleType, 1]()
            var typed_definition = (
                definition^.into_text[WorkflowDefinitionId.RoleType, 2]()
            )
            return Self(
                WorkflowHandle(typed_run^, typed_definition^, typed_version),
                compatibility^,
                input^,
                typed_status^,
                execution,
                revision,
                typed_waiting^,
                typed_wake^,
                typed_deadline^,
            )
        except error:
            raise WorkflowError(WorkflowError.InvalidIdentity)


@fieldwise_init
struct RecordedActivity[B: EncodedValue](Movable):
    var identity: WorkflowActivityId
    var attempt: UInt32
    var encoded_input: Self.B
    var outcome: EncodedWorkflowOutcome[Self.B]

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.identity.try_clone(),
            self.attempt,
            self.encoded_input.try_clone(),
            self.outcome.try_clone(),
        )

    @staticmethod
    def _from_raw(
        var value: _Activity[_ErasedIdentity, Self.B]
    ) raises WorkflowError -> Self:
        var identity, attempt, input, outcome = value^.into_parts()
        if attempt <= 0 or attempt > Int(UInt32.max):
            raise WorkflowError(WorkflowError.InvalidIdentity)
        try:
            var typed = identity^.into_stable[WorkflowActivityId.RoleType, 3]()
            return Self(typed^, UInt32(attempt), input^, outcome^)
        except error:
            raise WorkflowError(WorkflowError.InvalidIdentity)

    def _erase(
        deinit self,
    ) raises WorkflowError -> _Activity[_ErasedIdentity, Self.B]:
        if self.attempt == 0:
            raise WorkflowError(WorkflowError.InvalidIdentity)
        var attempt = Int(self.attempt)
        return _Activity(
            _ErasedIdentity.from_stable[WorkflowActivityId.RoleType, 3](
                self.identity^
            ),
            attempt,
            self.encoded_input^,
            self.outcome^,
        )


def _check[R: HasMemory & HasWorkflowEngine]():
    comptime assert (
        R.Engine.Key == _ErasedIdentity
    ), "typed workflow operations require the checked typed engine adapter"


def _conversion_failure[
    E: Movable & Deinitable
](error: WorkflowError) -> FailureReason[E]:
    # A malformed typed identity is a local interpreter invariant, never an
    # application/provider E. Preserve its diagnostic code on a library defect.
    return .defected(
        Defect.library(LibraryDefect.MissingInterpreterOutcome, code=error.code)
    )


def _head_result[
    R: HasMemory & HasWorkflowEngine
](var raw: _Head[R.Engine.Key, R.Engine.Bytes]) -> Exit[
    WorkflowHead[R.Engine.Bytes], R.Engine.Error
]:
    _check[R]()
    try:
        return .success(
            WorkflowHead[R.Engine.Bytes]._from_raw(
                rebind_var[_Head[_ErasedIdentity, R.Engine.Bytes]](raw^)
            )
        )
    except error:
        return .failure(_conversion_failure[R.Engine.Error](error))


def _register[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](value: WorkflowRegistration[R.Engine.Bytes], mut env: R) -> Exit[
    NoneType, R.Engine.Error
]:
    var copied: WorkflowRegistration[R.Engine.Bytes]
    try:
        copied = value.try_clone()
    except error:
        return .failure(.expected(on_memory(error)))
    _check[R]()
    var raw = rebind_var[_Registration[R.Engine.Key, R.Engine.Bytes]](
        copied^._erase()
    )
    try:
        env.workflow_engine().register_now(raw)
        return .success(None)
    except error:
        return .failure(.expected(error^))


def register[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var value: WorkflowRegistration[R.Engine.Bytes],
    mut construction: PreparedMemory,
) -> Effect[NoneType, R.Engine.Error, R]:
    _check[R]()
    return Effect[NoneType, R.Engine.Error, R].leaf_reason[
        WorkflowRegistration[R.Engine.Bytes], _register[R, on_memory], on_memory
    ](value^, construction)


def _start[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](value: Tuple[WorkflowHandle, R.Engine.Bytes], mut env: R) -> Exit[
    WorkflowHead[R.Engine.Bytes], R.Engine.Error
]:
    var copied: WorkflowHandle
    try:
        copied = value[0].try_clone()
    except error:
        return .failure(.expected(on_memory(error)))
    _check[R]()
    var handle = rebind_var[_Handle[R.Engine.Key]](copied^._erase())
    var raw: _Head[R.Engine.Key, R.Engine.Bytes]
    try:
        raw = env.workflow_engine().start_now(handle, value[1])
    except error:
        return .failure(.expected(error^))
    return _head_result[R](raw^)


def start[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var handle: WorkflowHandle,
    var input: R.Engine.Bytes,
    mut construction: PreparedMemory,
) -> Effect[WorkflowHead[R.Engine.Bytes], R.Engine.Error, R]:
    _check[R]()
    return Effect[WorkflowHead[R.Engine.Bytes], R.Engine.Error, R].leaf_reason[
        Tuple[WorkflowHandle, R.Engine.Bytes], _start[R, on_memory], on_memory
    ]((handle^, input^), construction)


def _inspect[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](run: WorkflowRunId, mut env: R) -> Exit[
    Optional[WorkflowHead[R.Engine.Bytes]], R.Engine.Error
]:
    var copied: WorkflowRunId
    try:
        copied = run.try_clone()
    except error:
        return .failure(.expected(on_memory(error)))
    _check[R]()
    var key = rebind_var[R.Engine.Key](
        _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](copied^)
    )
    var raw: Optional[_Head[R.Engine.Key, R.Engine.Bytes]]
    try:
        raw = env.workflow_engine().inspect_now(key)
    except error:
        return .failure(.expected(error^))
    if not raw:
        return .success(None)
    var converted = _head_result[R](raw.take())
    try:
        return .success(
            Optional[WorkflowHead[R.Engine.Bytes]](value=converted^.take())
        )
    except reason:
        return .failure(reason^)


def inspect[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](var run: WorkflowRunId, mut construction: PreparedMemory) -> Effect[
    Optional[WorkflowHead[R.Engine.Bytes]], R.Engine.Error, R
]:
    _check[R]()
    return Effect[
        Optional[WorkflowHead[R.Engine.Bytes]], R.Engine.Error, R
    ].leaf_reason[WorkflowRunId, _inspect[R, on_memory], on_memory](
        run^, construction
    )


from . import operations as _operations
from .activity import activity as _activity


def _raw_run[
    R: HasMemory & HasWorkflowEngine
](var run: WorkflowRunId) -> R.Engine.Key:
    _check[R]()
    # SAFETY: the typed-provider check fixes the key representation exactly.
    return rebind_var[R.Engine.Key](
        _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](run^)
    )


def _transition[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    capture: Tuple[
        WorkflowRunId,
        _Checkpoint,
        Optional[EncodedWorkflowOutcome[R.Engine.Bytes]],
        WorkflowStatus[R.Engine.Bytes],
    ],
    mut env: R,
) -> Exit[WorkflowHead[R.Engine.Bytes], R.Engine.Error]:
    var copied: WorkflowRunId
    try:
        copied = capture[0].try_clone()
    except error:
        return .failure(.expected(on_memory(error)))
    var raw: _Head[R.Engine.Key, R.Engine.Bytes]
    try:
        raw = env.workflow_engine().transition_checked_now(
            _raw_run[R](copied^), capture[1], capture[2], capture[3]._raw_code()
        )
    except error:
        return .failure(.expected(error^))
    return _head_result[R](raw^)


def transition[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: WorkflowRunId,
    var expected: WorkflowCheckpoint[R.Engine.Bytes],
    var next_status: WorkflowStatus[R.Engine.Bytes],
    mut construction: PreparedMemory,
) -> Effect[WorkflowHead[R.Engine.Bytes], R.Engine.Error, R]:
    _check[R]()
    var checkpoint, outcome = expected^.into_raw_parts()
    return Effect[WorkflowHead[R.Engine.Bytes], R.Engine.Error, R].leaf_reason[
        Tuple[
            WorkflowRunId,
            _Checkpoint,
            Optional[EncodedWorkflowOutcome[R.Engine.Bytes]],
            WorkflowStatus[R.Engine.Bytes],
        ],
        _transition[R, on_memory],
        on_memory,
    ]((run^, checkpoint, outcome^, next_status^), construction)


def _complete[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    capture: Tuple[WorkflowRunId, EncodedWorkflowOutcome[R.Engine.Bytes]],
    mut env: R,
) -> Exit[WorkflowHead[R.Engine.Bytes], R.Engine.Error]:
    var copied: WorkflowRunId
    try:
        copied = capture[0].try_clone()
    except error:
        return .failure(.expected(on_memory(error)))
    var raw: _Head[R.Engine.Key, R.Engine.Bytes]
    try:
        raw = env.workflow_engine().complete_now(
            _raw_run[R](copied^), capture[1]
        )
    except error:
        return .failure(.expected(error^))
    return _head_result[R](raw^)


def complete[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: WorkflowRunId,
    var outcome: EncodedWorkflowOutcome[R.Engine.Bytes],
    mut construction: PreparedMemory,
) -> Effect[WorkflowHead[R.Engine.Bytes], R.Engine.Error, R]:
    _check[R]()
    return Effect[WorkflowHead[R.Engine.Bytes], R.Engine.Error, R].leaf_reason[
        Tuple[WorkflowRunId, EncodedWorkflowOutcome[R.Engine.Bytes]],
        _complete[R, on_memory],
        on_memory,
    ]((run^, outcome^), construction)


def _activity_result[
    R: HasMemory & HasWorkflowEngine
](var raw: _Activity[R.Engine.Key, R.Engine.Bytes]) -> Exit[
    RecordedActivity[R.Engine.Bytes], R.Engine.Error
]:
    _check[R]()
    try:
        return .success(
            RecordedActivity[R.Engine.Bytes]._from_raw(
                rebind_var[_Activity[_ErasedIdentity, R.Engine.Bytes]](raw^)
            )
        )
    except error:
        return .failure(_conversion_failure[R.Engine.Error](error))


def _record_activity[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    capture: Tuple[WorkflowRunId, RecordedActivity[R.Engine.Bytes]], mut env: R
) -> Exit[RecordedActivity[R.Engine.Bytes], R.Engine.Error]:
    var run: WorkflowRunId
    var record: RecordedActivity[R.Engine.Bytes]
    try:
        run = capture[0].try_clone()
        record = capture[1].try_clone()
    except error:
        return .failure(.expected(on_memory(error)))
    var stored: _Activity[_ErasedIdentity, R.Engine.Bytes]
    try:
        stored = record^._erase()
    except error:
        return .failure(_conversion_failure[R.Engine.Error](error))
    var raw: _Activity[R.Engine.Key, R.Engine.Bytes]
    try:
        raw = env.workflow_engine().record_activity_now(
            _raw_run[R](run^),
            rebind_var[_Activity[R.Engine.Key, R.Engine.Bytes]](stored^),
        )
    except error:
        return .failure(.expected(error^))
    return _activity_result[R](raw^)


def record_activity[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: WorkflowRunId,
    var record: RecordedActivity[R.Engine.Bytes],
    mut construction: PreparedMemory,
) -> Effect[RecordedActivity[R.Engine.Bytes], R.Engine.Error, R]:
    _check[R]()
    return Effect[
        RecordedActivity[R.Engine.Bytes], R.Engine.Error, R
    ].leaf_reason[
        Tuple[WorkflowRunId, RecordedActivity[R.Engine.Bytes]],
        _record_activity[R, on_memory],
        on_memory,
    ](
        (run^, record^), construction
    )


def _inspect_activity[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    capture: Tuple[WorkflowRunId, WorkflowActivityId, UInt32], mut env: R
) -> Exit[Optional[RecordedActivity[R.Engine.Bytes]], R.Engine.Error]:
    if capture[2] == 0:
        return .failure(
            _conversion_failure[R.Engine.Error](
                WorkflowError(WorkflowError.InvalidIdentity)
            )
        )
    var run: WorkflowRunId
    var identity: WorkflowActivityId
    try:
        run = capture[0].try_clone()
        identity = capture[1].try_clone()
    except error:
        return .failure(.expected(on_memory(error)))
    var key = rebind_var[R.Engine.Key](
        _ErasedIdentity.from_stable[WorkflowActivityId.RoleType, 3](identity^)
    )
    var raw: Optional[_Activity[R.Engine.Key, R.Engine.Bytes]]
    try:
        raw = env.workflow_engine().inspect_activity_now(
            _raw_run[R](run^), key, Int(capture[2])
        )
    except error:
        return .failure(.expected(error^))
    if not raw:
        return .success(None)
    var converted = _activity_result[R](raw.take())
    try:
        return .success(
            Optional[RecordedActivity[R.Engine.Bytes]](value=converted^.take())
        )
    except reason:
        return .failure(reason^)


def inspect_activity[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: WorkflowRunId,
    var identity: WorkflowActivityId,
    attempt: UInt32,
    mut construction: PreparedMemory,
) -> Effect[Optional[RecordedActivity[R.Engine.Bytes]], R.Engine.Error, R]:
    _check[R]()
    return Effect[
        Optional[RecordedActivity[R.Engine.Bytes]], R.Engine.Error, R
    ].leaf_reason[
        Tuple[WorkflowRunId, WorkflowActivityId, UInt32],
        _inspect_activity[R, on_memory],
        on_memory,
    ](
        (run^, identity^, attempt), construction
    )


def activity[
    R: HasMemory & HasWorkflowEngine,
    body: def(R.Engine.Bytes, mut R) thin -> Effect[
        EncodedWorkflowOutcome[R.Engine.Bytes], R.Engine.Error, R
    ],
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: WorkflowRunId,
    var identity: WorkflowActivityId,
    attempt: UInt32,
    var input: R.Engine.Bytes,
    mut construction: PreparedMemory,
) -> Effect[EncodedWorkflowOutcome[R.Engine.Bytes], R.Engine.Error, R]:
    _check[R]()
    # SAFETY: the checked typed provider fixes the internal activity key layout.
    var key = rebind_var[R.Engine.Key](
        _ErasedIdentity.from_stable[WorkflowActivityId.RoleType, 3](identity^)
    )
    return _activity[R, body, on_memory](
        _raw_run[R](run^), key^, Int(attempt), input^, construction
    )
