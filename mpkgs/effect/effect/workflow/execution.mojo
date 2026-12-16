"""Typed workflow admission and replay over the selected workflow provider."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..runtime.poll import PendingOperation, RunContext
from ..core.outcome import PrimaryOutcome
from ..core.defect import Defect, LibraryDefect
from ..scope.finalization import ensuring_with_storage
from std.builtin.rebind import rebind_var, rebind
from ..core.computation import (
    Effect,
    EffectConstruction,
    _refused,
    _capacity_exit,
    Exit,
)
from ..core.outcome import Outcome, FailureReason
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.identity import _ErasedIdentity
from ..core.encoded import EncodedBytes
from ..memory.storage import HasMemory, PreparedMemory, MemoryError, SharedSlot
from .definition import WorkflowDefinition
from .codec import WorkflowCodecError
from .identity import WorkflowRunId
from .typed import WorkflowHandle
from .types import (
    StoredWorkflowHandle as _RawHandle,
    StoredWorkflowRegistration as _RawRegistration,
    EncodedWorkflowOutcome as _EncodedOutcome,
)
from .types import (
    HasWorkflowEngine,
    StoredWorkflowCheckpoint as WorkflowCheckpoint,
    StoredWorkflowStatus as WorkflowStatus,
    StoredWorkflowHead as WorkflowHead,
)
from .durable import Durable


@fieldwise_init
struct _Completed[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var outcome: Outcome[Self.A, Self.E]

    def take(deinit self) -> Outcome[Self.A, Self.E]:
        return self.outcome^


@fieldwise_init
struct _Busy:
    pass


@fieldwise_init
struct _Ready:
    pass


@fieldwise_init
struct _Suspended:
    pass


@fieldwise_init
struct _Cancelled:
    pass


@fieldwise_init
struct _Abandoned:
    pass


struct WorkflowRunResult[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[
        _Completed[Self.A, Self.E],
        _Busy,
        _Ready,
        _Suspended,
        _Cancelled,
        _Abandoned,
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def completed(var outcome: Outcome[Self.A, Self.E]) -> Self:
        return Self(_Completed[Self.A, Self.E](outcome^))

    def is_completed(self) -> Bool:
        return self._arm.isa[_Completed[Self.A, Self.E]]()

    def take_completed(deinit self) raises Self -> Outcome[Self.A, Self.E]:
        if not self.is_completed():
            raise self^
        var completed = self._arm^.unwrap[_Completed[Self.A, Self.E]]()
        return completed^.take()

    def kind(self) -> Int:
        if self.is_completed():
            return 0
        if self._arm.isa[_Busy]():
            return 1
        if self._arm.isa[_Ready]():
            return 2
        if self._arm.isa[_Suspended]():
            return 3
        if self._arm.isa[_Cancelled]():
            return 4
        return 5


struct WorkflowStep[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[_Completed[Self.A, Self.E], _Suspended]

    def __init__(
        out self, var arm: Variant[_Completed[Self.A, Self.E], _Suspended]
    ):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def completed(var outcome: Outcome[Self.A, Self.E]) -> Self:
        return Self(_Completed[Self.A, Self.E](outcome^))

    @staticmethod
    def suspended() -> Self:
        return Self(_Suspended())

    def is_suspended(self) -> Bool:
        return self._arm.isa[_Suspended]()

    def _take_completed(deinit self) -> Outcome[Self.A, Self.E]:
        var arm = self._arm^.unwrap[_Completed[Self.A, Self.E]]()
        return arm^.take()

    def take_completed(deinit self) raises Self -> Outcome[Self.A, Self.E]:
        if self.is_suspended():
            raise self^
        return self^._take_completed()


def _completed_step[
    A: Movable & Deinitable, E: Movable & Deinitable
](var outcome: Outcome[A, E]) -> WorkflowStep[A, E]:
    return WorkflowStep[A, E].completed(outcome^)


def _identity_step[
    A: Movable & Deinitable, E: Movable & Deinitable
](var step: WorkflowStep[A, E]) -> WorkflowStep[A, E]:
    return step^


@fieldwise_init
struct _Engine[EE: Movable & Deinitable](Movable):
    var error: Self.EE


@fieldwise_init
struct _Body[BE: Movable & Deinitable](Movable):
    var error: Self.BE

    def take(deinit self) -> Self.BE:
        return self.error^


@fieldwise_init
struct _Codec(Movable):
    var error: WorkflowCodecError


@fieldwise_init
struct _Recovery[EE: Movable & Deinitable, BE: Movable & Deinitable](Movable):
    var body: Optional[Self.BE]
    var source: Self.EE
    var checkpoint: WorkflowCheckpoint
    var run: WorkflowRunId


@fieldwise_init
struct _RecoveryMismatch[BE: Movable & Deinitable](Movable):
    var body: Optional[Self.BE]


@fieldwise_init
struct _Uncertain[EE: Movable & Deinitable](Movable):
    var run: WorkflowRunId
    var source: Self.EE


@fieldwise_init
struct _StartedMismatch:
    pass


@fieldwise_init
struct _RunningMismatch:
    pass


@fieldwise_init
struct _CompletionMismatch:
    pass


@fieldwise_init
struct _InputConsumed:
    pass


@fieldwise_init
struct _UnregisteredSuspension:
    pass


struct WorkflowRunError[EE: Movable & Deinitable, BE: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[
        _Engine[Self.EE],
        _Body[Self.BE],
        _Codec,
        _Recovery[Self.EE, Self.BE],
        _RecoveryMismatch[Self.BE],
        _Uncertain[Self.EE],
        _StartedMismatch,
        _RunningMismatch,
        _CompletionMismatch,
        _InputConsumed,
        _UnregisteredSuspension,
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.EE]()
        require_owned_capture[Self.BE]()

    @staticmethod
    def engine(var error: Self.EE) -> Self:
        return Self(_Engine[Self.EE](error^))

    @staticmethod
    def body(var error: Self.BE) -> Self:
        return Self(_Body[Self.BE](error^))

    @staticmethod
    def codec(var error: WorkflowCodecError) -> Self:
        return Self(_Codec(error^))

    def is_body(self) -> Bool:
        return self._arm.isa[_Body[Self.BE]]()

    def is_unregistered_suspension(self) -> Bool:
        return self._arm.isa[_UnregisteredSuspension]()

    def is_recovery(self) -> Bool:
        return self._arm.isa[_Recovery[Self.EE, Self.BE]]()

    def recovery_checkpoint(self) -> Optional[WorkflowCheckpoint]:
        if self.is_recovery():
            return self._arm[_Recovery[Self.EE, Self.BE]].checkpoint
        return None

    def take_body(deinit self) -> Self.BE:
        var arm = self._arm^.unwrap[_Body[Self.BE]]()
        return arm^.take()


@fieldwise_init
struct _ExecutionRun[EE: Movable & Deinitable, BE: Movable & Deinitable](
    Movable
):
    var error: WorkflowRunError[Self.EE, Self.BE]

    def take(deinit self) -> WorkflowRunError[Self.EE, Self.BE]:
        return self.error^


@fieldwise_init
struct _ExecutionMemory(Movable):
    var error: MemoryError

    def take(deinit self) -> MemoryError:
        return self.error^


struct _ExecutionFailure[EE: Movable & Deinitable, BE: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Run = WorkflowRunError[Self.EE, Self.BE]
    comptime Arm = Variant[_ExecutionRun[Self.EE, Self.BE], _ExecutionMemory]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Run.Arm):
        self._arm = _ExecutionRun[Self.EE, Self.BE](Self.Run(arm^))

    def __init__(out self, *, var storage: Self.Arm):
        self._arm = storage^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Run]()

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(storage=_ExecutionMemory(error.copy()))

    @staticmethod
    def engine(var error: Self.EE) -> Self:
        return Self(
            storage=_ExecutionRun[Self.EE, Self.BE](Self.Run.engine(error^))
        )

    @staticmethod
    def body(var error: Self.BE) -> Self:
        return Self(
            storage=_ExecutionRun[Self.EE, Self.BE](Self.Run.body(error^))
        )

    @staticmethod
    def codec(var error: WorkflowCodecError) -> Self:
        return Self(
            storage=_ExecutionRun[Self.EE, Self.BE](Self.Run.codec(error^))
        )

    def is_body(self) -> Bool:
        return (
            self._arm.isa[_ExecutionRun[Self.EE, Self.BE]]()
            and self._arm[_ExecutionRun[Self.EE, Self.BE]].error.is_body()
        )

    def take_body(deinit self) -> Self.BE:
        var run = self._arm^.unwrap[_ExecutionRun[Self.EE, Self.BE]]()
        return run^.take().take_body()

    def is_memory(self) -> Bool:
        return self._arm.isa[_ExecutionMemory]()

    def take_memory(deinit self) -> MemoryError:
        var arm = self._arm^.unwrap[_ExecutionMemory]()
        return arm^.take()

    def take_run(deinit self) -> Self.Run:
        var arm = self._arm^.unwrap[_ExecutionRun[Self.EE, Self.BE]]()
        return arm^.take()


@fieldwise_init
struct _Claim[I: Movable & Deinitable](Movable):
    var input: Self.I
    var checkpoint: WorkflowCheckpoint

    def into_parts(deinit self) -> Tuple[Self.I, WorkflowCheckpoint]:
        return (self.input^, self.checkpoint)


struct _ResetReceipt[ErrorType: Movable & Deinitable](PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[Self.ErrorType]
    var result: Optional[Exit[NoneType, Self.ErrorType]]

    def __init__(out self, var result: Exit[NoneType, Self.ErrorType]):
        self.result = result^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.ErrorType]]:
        if not self.result:
            return None
        return self.result.take()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


struct _Invocation(Movable, UnsafeAuditedCapture):
    var checkpoint: Optional[WorkflowCheckpoint]
    var recovery_run: Optional[WorkflowRunId]
    var recovery_key: Optional[_ErasedIdentity]

    def __init__(out self, var run: WorkflowRunId, var key: _ErasedIdentity):
        self.checkpoint = None
        self.recovery_run = run^
        self.recovery_key = key^

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


struct _RunState[
    I: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var definition: WorkflowDefinition[Self.I, Self.A, Self.E]
    var handle: WorkflowHandle
    var input: Optional[Self.I]
    var encoded: Optional[EncodedBytes]
    var pending_reset: Optional[WorkflowCheckpoint]
    var gate: BlockingSpinLock

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[WorkflowDefinition[Self.I, Self.A, Self.E]]()

    def __init__(
        out self,
        var definition: WorkflowDefinition[Self.I, Self.A, Self.E],
        var handle: WorkflowHandle,
        var input: Self.I,
    ):
        self.definition = definition^
        self.handle = handle^
        self.input = input^
        self.encoded = None
        self.pending_reset = None
        self.gate = BlockingSpinLock()


struct _WorkflowExecution[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    BE: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    C: Movable & Deinitable,
    BodyResult: Movable & Deinitable,
    body: def(C, var I) thin -> Durable[BodyResult, BE, R],
    normalize: def(var BodyResult) thin -> WorkflowStep[A, E],
](Movable, UnsafeAuditedCapture):
    comptime Error = WorkflowRunError[Self.R.Engine.Error, Self.BE]
    comptime Failure = _ExecutionFailure[Self.R.Engine.Error, Self.BE]
    comptime Result = WorkflowRunResult[Self.A, Self.E]
    comptime Step = WorkflowStep[Self.A, Self.E]
    comptime State = _RunState[Self.I, Self.A, Self.E]
    comptime Admission = Variant[_Claim[Self.I], Self.Result]
    var definition: WorkflowDefinition[Self.I, Self.A, Self.E]
    var capture: SharedSlot[Self.C]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.BodyResult]()
        comptime assert (
            Self.R.Engine.Key == _ErasedIdentity
        ), "typed workflows require canonical workflow identities"
        comptime assert (
            Self.R.Engine.Bytes == EncodedBytes
        ), "typed workflows require canonical encoded bytes"

    @staticmethod
    def new(
        var definition: WorkflowDefinition[Self.I, Self.A, Self.E],
        var capture: Self.C,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        Self.audit_capture()
        var slot = controls.reserve[Self.C]()
        return Self(definition^, slot^.initialize(capture^).share())

    def __init__(
        out self,
        var definition: WorkflowDefinition[Self.I, Self.A, Self.E],
        var capture: SharedSlot[Self.C],
    ):
        self.definition = definition^
        self.capture = capture^

    @staticmethod
    def _admit(
        capture: Tuple[SharedSlot[Self.State], SharedSlot[_Invocation]],
        mut env: Self.R,
    ) -> Exit[Self.Admission, Self.Failure]:
        var pointer = capture[0]._unsafe_mut_pointer()
        var selected: Optional[EncodedBytes] = None
        var input: Optional[Self.I] = None
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            if pointer[].encoded:
                try:
                    selected = pointer[].encoded.value().try_clone()
                except error:
                    return _capacity_exit[Self.Admission, Self.Failure](
                        Self.Failure.memory, error
                    )
            else:
                if not pointer[].input:
                    return .failure(
                        FailureReason[Self.Failure].expected(
                            Self.Failure(_InputConsumed())
                        )
                    )
                input = pointer[].input.take()
        if input:
            try:
                selected = pointer[].definition.encode_input_bytes(
                    input.value()
                )
            except error:
                return .failure(
                    FailureReason[Self.Failure].expected(
                        Self.Failure.codec(error^)
                    )
                )
            var retained: EncodedBytes
            try:
                retained = selected.value().try_clone()
            except error:
                return _capacity_exit[Self.Admission, Self.Failure](
                    Self.Failure.memory, error
                )
            with BlockingScopedLock(Pointer(to=pointer[].gate)):
                pointer[].encoded = retained^
        var encoded = selected.take()
        var registration: type_of(pointer[].definition.registration()._erase())
        var handle: type_of(pointer[].handle.try_clone()._erase())
        try:
            registration = pointer[].definition.registration()._erase()
            handle = pointer[].handle.try_clone()._erase()
        except error:
            return _capacity_exit[Self.Admission, Self.Failure](
                Self.Failure.memory, error
            )
        var snapshot: WorkflowHead[_ErasedIdentity, EncodedBytes]
        try:
            env.workflow_engine().register_now(
                rebind[
                    _RawRegistration[Self.R.Engine.Key, Self.R.Engine.Bytes]
                ](registration)
            )
            snapshot = rebind_var[WorkflowHead[_ErasedIdentity, EncodedBytes]](
                env.workflow_engine().start_now(
                    rebind[_RawHandle[Self.R.Engine.Key]](handle),
                    rebind[Self.R.Engine.Bytes](encoded),
                )
            )
        except error:
            return .failure(
                FailureReason[Self.Failure].expected(
                    Self.Failure.engine(error^)
                )
            )
        if (
            not snapshot.handle.equals(handle)
            or not snapshot.compatibility.equals(
                pointer[].definition.compatibility
            )
            or not snapshot.encoded_input.equals(encoded)
        ):
            return .failure(
                FailureReason[Self.Failure].expected(
                    Self.Failure(_StartedMismatch())
                )
            )
        var pending: Optional[WorkflowCheckpoint]
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            pending = pointer[].pending_reset
        if pending:
            var fence = pending.value()
            if snapshot.status == WorkflowStatus.Running:
                var recovery_run: WorkflowRunId
                try:
                    recovery_run = pointer[].handle.run.try_clone()
                except error:
                    return _capacity_exit[Self.Admission, Self.Failure](
                        Self.Failure.memory, error
                    )
                try:
                    snapshot = rebind_var[
                        WorkflowHead[_ErasedIdentity, EncodedBytes]
                    ](
                        env.workflow_engine().transition_now(
                            rebind[Self.R.Engine.Key](handle.run),
                            fence,
                            WorkflowStatus.Ready,
                        )
                    )
                except error:
                    return .failure(
                        FailureReason[Self.Failure].expected(
                            Self.Failure(
                                _Recovery[Self.R.Engine.Error, Self.BE](
                                    None, error^, fence, recovery_run^
                                )
                            )
                        )
                    )
                if (
                    not snapshot.handle.run.equals(handle.run)
                    or snapshot.status != WorkflowStatus.Ready
                    or snapshot.execution != fence.execution
                ):
                    return .failure(
                        FailureReason[Self.Failure].expected(
                            Self.Failure(_RecoveryMismatch[Self.BE](None))
                        )
                    )
                with BlockingScopedLock(Pointer(to=pointer[].gate)):
                    pointer[].pending_reset = None
            elif (
                snapshot.status == WorkflowStatus.Ready
                and snapshot.execution != fence.execution
            ):
                return .failure(
                    FailureReason[Self.Failure].expected(
                        Self.Failure(_RecoveryMismatch[Self.BE](None))
                    )
                )
            elif snapshot.execution == fence.execution and (
                snapshot.status == WorkflowStatus.Ready
                or snapshot.status == WorkflowStatus.Completed
            ):
                with BlockingScopedLock(Pointer(to=pointer[].gate)):
                    pointer[].pending_reset = None
            if (
                not snapshot.handle.equals(handle)
                or not snapshot.compatibility.equals(
                    pointer[].definition.compatibility
                )
                or not snapshot.encoded_input.equals(encoded)
            ):
                return .failure(
                    FailureReason[Self.Failure].expected(
                        Self.Failure(_StartedMismatch())
                    )
                )
        if snapshot.status == WorkflowStatus.Completed:
            if not snapshot.outcome:
                return .failure(
                    FailureReason[Self.Failure].expected(
                        Self.Failure(_CompletionMismatch())
                    )
                )
            try:
                return .success(
                    Self.Admission(
                        Self.Result.completed(
                            pointer[].definition.decode_outcome(
                                snapshot.outcome.value()
                            )
                        )
                    )
                )
            except error:
                return .failure(
                    FailureReason[Self.Failure].expected(
                        Self.Failure.codec(error^)
                    )
                )
        if snapshot.status == WorkflowStatus.Running:
            return .success(Self.Admission(Self.Result(_Busy())))
        if snapshot.status == WorkflowStatus.Suspended:
            return .success(Self.Admission(Self.Result(_Suspended())))
        if snapshot.status == WorkflowStatus.Cancelled:
            return .success(Self.Admission(Self.Result(_Cancelled())))
        if snapshot.status == WorkflowStatus.Abandoned:
            return .success(Self.Admission(Self.Result(_Abandoned())))
        var decoded: Self.I
        try:
            decoded = pointer[].definition.decode_input_bytes(
                snapshot.encoded_input.as_span()
            )
        except error:
            return .failure(
                FailureReason[Self.Failure].expected(Self.Failure.codec(error^))
            )
        var running: WorkflowHead[_ErasedIdentity, EncodedBytes]
        try:
            running = rebind_var[WorkflowHead[_ErasedIdentity, EncodedBytes]](
                env.workflow_engine().transition_now(
                    rebind[Self.R.Engine.Key](handle.run),
                    snapshot.checkpoint(),
                    WorkflowStatus.Running,
                )
            )
        except error:
            return .failure(
                FailureReason[Self.Failure].expected(
                    Self.Failure.engine(error^)
                )
            )
        if (
            not running.handle.run.equals(handle.run)
            or running.status != WorkflowStatus.Running
        ):
            return .failure(
                FailureReason[Self.Failure].expected(
                    Self.Failure(_RunningMismatch())
                )
            )
        capture[1]._unsafe_mut_pointer()[].checkpoint = running.checkpoint()
        return .success(
            Self.Admission(_Claim[Self.I](decoded^, running.checkpoint()))
        )

    @staticmethod
    def _reset(
        state: SharedSlot[Self.State],
        checkpoint: WorkflowCheckpoint,
        var run: WorkflowRunId,
        var key: _ErasedIdentity,
        var body_error: Optional[Self.BE],
        mut env: Self.R,
    ) -> Exit[Optional[Self.BE], Self.Failure]:
        var pointer = state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            pointer[].pending_reset = checkpoint
        var ready: WorkflowHead[_ErasedIdentity, EncodedBytes]
        try:
            ready = rebind_var[WorkflowHead[_ErasedIdentity, EncodedBytes]](
                env.workflow_engine().transition_now(
                    rebind[Self.R.Engine.Key](key),
                    checkpoint,
                    WorkflowStatus.Ready,
                )
            )
        except error:
            return .failure(
                FailureReason[Self.Failure].expected(
                    Self.Failure(
                        _Recovery[Self.R.Engine.Error, Self.BE](
                            body_error^, error^, checkpoint, run^
                        )
                    )
                )
            )
        if (
            ready.status != WorkflowStatus.Ready
            or ready.execution != checkpoint.execution
        ):
            return .failure(
                FailureReason[Self.Failure].expected(
                    Self.Failure(_RecoveryMismatch[Self.BE](body_error^))
                )
            )
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            pointer[].pending_reset = None
        return .success(body_error^)

    @staticmethod
    def _reset_interrupted(
        capture: Tuple[SharedSlot[Self.State], SharedSlot[_Invocation]],
        primary: PrimaryOutcome[Self.Failure],
        mut env: Self.R,
    ) raises FailureReason[Self.Failure] -> _ResetReceipt[Self.Failure]:
        var invocation = capture[1]._unsafe_mut_pointer()
        if not primary.is_success() and invocation[].checkpoint:
            var checkpoint = invocation[].checkpoint.take()
            var reset = Self._reset(
                capture[0],
                checkpoint,
                invocation[].recovery_run.take(),
                invocation[].recovery_key.take(),
                None,
                env,
            )
            try:
                _ = reset^.take()
            except reason:
                return _ResetReceipt[Self.Failure](
                    Exit[NoneType, Self.Failure].failure(reason^)
                )
        return _ResetReceipt[Self.Failure](
            Exit[NoneType, Self.Failure].success(None)
        )

    @staticmethod
    def _reset_body_once(
        var capture: Tuple[
            SharedSlot[Self.State],
            SharedSlot[_Invocation],
            WorkflowCheckpoint,
            Self.BE,
        ],
        mut env: Self.R,
    ) -> Exit[Self.Step, Self.Failure]:
        var state, invocation, checkpoint, body_error = capture^
        var custody = invocation._unsafe_mut_pointer()
        custody[].checkpoint = None
        var reset = Self._reset(
            state,
            checkpoint,
            custody[].recovery_run.take(),
            custody[].recovery_key.take(),
            Optional[Self.BE](body_error^),
            env,
        )
        var original: Optional[Self.BE]
        try:
            original = reset^.take()
        except reason:
            return .failure(reason^)
        # This entry always supplies Some(body); a successful reset returns it.
        return .failure(
            FailureReason[Self.Failure].expected(
                Self.Failure.body(original.take())
            )
        )

    @staticmethod
    def _recover_body(
        capture: Tuple[
            SharedSlot[Self.State],
            SharedSlot[_Invocation],
            WorkflowCheckpoint,
            EffectConstruction[Self.Failure, Self.R],
        ],
        var error: Self.Failure,
        mut env: Self.R,
    ) -> Effect[Self.Step, Self.Failure, Self.R]:
        if not error.is_body():
            return Effect[
                Self.Step, Self.Failure, Self.R
            ].from_result_once_with_storage(
                capture[3], Outcome[Self.Step, Self.Failure].failure(error^)
            )
        var state: SharedSlot[Self.State]
        var invocation: SharedSlot[_Invocation]
        try:
            state = capture[0].try_clone()
            invocation = capture[1].try_clone()
        except refusal:
            return Effect[Self.Step, Self.Failure, Self.R].refused(
                refusal^, capture[3]._on_memory
            )
        var body_error = error^.take_body()
        return (
            Effect[Self.Step, Self.Failure, Self.R]
            .leaf_once_reason_with_storage[
                Tuple[
                    SharedSlot[Self.State],
                    SharedSlot[_Invocation],
                    WorkflowCheckpoint,
                    Self.BE,
                ],
                Self._reset_body_once,
            ](capture[3], (state^, invocation^, capture[2], body_error^))
            .uninterruptible_with_storage(capture[3])
        )

    @staticmethod
    def _map_body(unused: NoneType, var error: Self.BE) -> Self.Failure:
        return Self.Failure.body(error^)

    @staticmethod
    def _complete(
        capture: Tuple[SharedSlot[Self.State], Outcome[Self.A, Self.E]],
        mut env: Self.R,
    ) -> Exit[NoneType, Self.Failure]:
        var state = capture[0]._unsafe_mut_pointer()
        var encoded: type_of(state[].definition.encode_outcome(capture[1]))
        try:
            encoded = state[].definition.encode_outcome(capture[1])
        except error:
            return .failure(
                FailureReason[Self.Failure].expected(Self.Failure.codec(error^))
            )
        var handle: type_of(state[].handle.try_clone()._erase())
        try:
            handle = state[].handle.try_clone()._erase()
        except error:
            return _capacity_exit[NoneType, Self.Failure](
                Self.Failure.memory, error
            )
        var run: WorkflowRunId
        try:
            run = state[].handle.run.try_clone()
        except refusal:
            return _capacity_exit[NoneType, Self.Failure](
                Self.Failure.memory, refusal
            )
        var recorded: WorkflowHead[_ErasedIdentity, EncodedBytes]
        try:
            recorded = rebind_var[WorkflowHead[_ErasedIdentity, EncodedBytes]](
                env.workflow_engine().complete_now(
                    rebind[Self.R.Engine.Key](handle.run),
                    rebind[_EncodedOutcome[Self.R.Engine.Bytes]](encoded),
                )
            )
        except error:
            return .failure(
                FailureReason[Self.Failure].expected(
                    Self.Failure(_Uncertain[Self.R.Engine.Error](run^, error^))
                )
            )
        if (
            not recorded.handle.run.equals(handle.run)
            or recorded.status != WorkflowStatus.Completed
            or not recorded.outcome
        ):
            return .failure(
                FailureReason[Self.Failure].expected(
                    Self.Failure(_CompletionMismatch())
                )
            )
        if not recorded.outcome.value().equals(encoded):
            return .failure(
                FailureReason[Self.Failure].expected(
                    Self.Failure(_CompletionMismatch())
                )
            )
        return .success(None)

    @staticmethod
    def _complete_once(
        var capture: Tuple[SharedSlot[Self.State], Outcome[Self.A, Self.E]],
        mut env: Self.R,
    ) -> Exit[Self.Result, Self.Failure]:
        var checked = Self._complete(capture, env)
        try:
            _ = checked^.take()
        except reason:
            return .failure(reason^)
        var _, outcome = capture^
        return .success(Self.Result.completed(outcome^))

    @staticmethod
    def _finish(
        capture: Tuple[
            SharedSlot[Self.State],
            SharedSlot[_Invocation],
            EffectConstruction[Self.Failure, Self.R],
        ],
        var step: Self.Step,
        mut env: Self.R,
    ) -> Effect[Self.Result, Self.Failure, Self.R]:
        capture[1]._unsafe_mut_pointer()[].checkpoint = None
        var state: SharedSlot[Self.State]
        try:
            state = capture[0].try_clone()
        except error:
            return Effect[Self.Result, Self.Failure, Self.R].refused(
                error^, capture[2]._on_memory
            )
        if step.is_suspended():
            return Effect[
                Self.Result, Self.Failure, Self.R
            ].leaf_reason_with_storage[
                SharedSlot[Self.State], Self._settle_suspended
            ](
                capture[2], state^
            )
        return Effect[
            Self.Result, Self.Failure, Self.R
        ].leaf_once_reason_with_storage[
            Tuple[SharedSlot[Self.State], Outcome[Self.A, Self.E]],
            Self._complete_once,
        ](
            capture[2], (state^, step^._take_completed())
        )

    @staticmethod
    def _settle_suspended(
        state: SharedSlot[Self.State], mut env: Self.R
    ) -> Exit[Self.Result, Self.Failure]:
        var handle: type_of(state.value().handle.try_clone()._erase())
        try:
            handle = state.value().handle.try_clone()._erase()
        except error:
            return _capacity_exit[Self.Result, Self.Failure](
                Self.Failure.memory, error
            )
        var observed: Optional[WorkflowHead[_ErasedIdentity, EncodedBytes]]
        try:
            observed = rebind_var[
                Optional[WorkflowHead[_ErasedIdentity, EncodedBytes]]
            ](
                env.workflow_engine().inspect_now(
                    rebind[Self.R.Engine.Key](handle.run)
                )
            )
        except error:
            return .failure(
                FailureReason[Self.Failure].expected(
                    Self.Failure.engine(error^)
                )
            )
        if observed:
            if observed.value().status == WorkflowStatus.Suspended:
                return .success(Self.Result(_Suspended()))
            if observed.value().status == WorkflowStatus.Ready:
                return .success(Self.Result(_Ready()))
        return .failure(
            FailureReason[Self.Failure].expected(
                Self.Failure(_UnregisteredSuspension())
            )
        )

    @staticmethod
    def _normalize(unused: NoneType, var value: Self.BodyResult) -> Self.Step:
        return Self.normalize(value^)

    @staticmethod
    def _next(
        capture: Tuple[
            SharedSlot[Self.State],
            SharedSlot[Self.C],
            SharedSlot[_Invocation],
            EffectConstruction[Self.Failure, Self.R],
        ],
        var admitted: Self.Admission,
        mut env: Self.R,
    ) -> Effect[Self.Result, Self.Failure, Self.R]:
        if admitted.isa[Self.Result]():
            return Effect[
                Self.Result, Self.Failure, Self.R
            ].from_result_once_with_storage(
                capture[3],
                Outcome[Self.Result, Self.Failure].success(
                    admitted^.unwrap[Self.Result]()
                ),
            )
        var claim = admitted^.unwrap[_Claim[Self.I]]()
        var input, checkpoint = claim^.into_parts()
        var program = Self.body(capture[1].value(), input^)._into_effect()
        var mapped_error = program^.map_error_with_storage[
            NoneType, Self.Failure, Self._map_body
        ](capture[3], None)
        var mapped = mapped_error^.map_with_storage[
            NoneType, Self.Step, Self._normalize
        ](capture[3], None)
        var state: SharedSlot[Self.State]
        var reset_state: SharedSlot[Self.State]
        var invocation: SharedSlot[_Invocation]
        var recovery_invocation: SharedSlot[_Invocation]
        var recovery_construction: EffectConstruction[Self.Failure, Self.R]
        var construction: EffectConstruction[Self.Failure, Self.R]
        try:
            state = capture[0].try_clone()
            reset_state = capture[0].try_clone()
            invocation = capture[2].try_clone()
            recovery_invocation = capture[2].try_clone()
            recovery_construction = capture[3].try_clone()
            construction = capture[3].try_clone()
        except error:
            return Effect[Self.Result, Self.Failure, Self.R].refused(
                error^, capture[3]._on_memory
            )
        var recovered = mapped^.catch_all_with_storage[
            Tuple[
                SharedSlot[Self.State],
                SharedSlot[_Invocation],
                WorkflowCheckpoint,
                EffectConstruction[Self.Failure, Self.R],
            ],
            Self._recover_body,
        ](
            capture[3],
            (
                reset_state^,
                recovery_invocation^,
                checkpoint,
                recovery_construction^,
            ),
        )
        return recovered^.flat_map_with_storage[
            Tuple[
                SharedSlot[Self.State],
                SharedSlot[_Invocation],
                EffectConstruction[Self.Failure, Self.R],
            ],
            Self.Result,
            Self._finish,
        ](capture[3], (state^, invocation^, construction^))

    def _run(
        self,
        var run: WorkflowRunId,
        var input: Self.I,
        construction: EffectConstruction[Self.Failure, Self.R],
    ) -> Effect[Self.Result, Self.Failure, Self.R]:
        Self.audit_capture()
        var state: SharedSlot[Self.State]
        var body_owner: SharedSlot[Self.C]
        var selected: EffectConstruction[Self.Failure, Self.R]
        try:
            var handle = WorkflowHandle(
                run^, self.definition.id.try_clone(), self.definition.version
            )
            var slot = construction.memory().reserve[Self.State]()
            state = (
                slot
                ^.initialize(
                    Self.State(self.definition.try_clone(), handle^, input^)
                ).share()
            )
            body_owner = self.capture.try_clone()
            selected = construction.try_clone()
        except error:
            return Effect[Self.Result, Self.Failure, Self.R].refused(
                error^, construction._on_memory
            )
        var seed = Effect[NoneType, Self.Failure, Self.R].sync_with_storage[
            NoneType, Self._unit
        ](construction, None)
        return seed^.flat_map_with_storage[
            Tuple[
                SharedSlot[Self.State],
                SharedSlot[Self.C],
                EffectConstruction[Self.Failure, Self.R],
            ],
            Self.Result,
            Self._begin,
        ](construction, (state^, body_owner^, selected^))

    @staticmethod
    def _unit(unused: NoneType) -> NoneType:
        return None

    @staticmethod
    def _begin(
        capture: Tuple[
            SharedSlot[Self.State],
            SharedSlot[Self.C],
            EffectConstruction[Self.Failure, Self.R],
        ],
        var unused: NoneType,
        mut env: Self.R,
    ) -> Effect[Self.Result, Self.Failure, Self.R]:
        var state: SharedSlot[Self.State]
        var next_state: SharedSlot[Self.State]
        var cleanup_state: SharedSlot[Self.State]
        var invocation: SharedSlot[_Invocation]
        var next_invocation: SharedSlot[_Invocation]
        var cleanup_invocation: SharedSlot[_Invocation]
        var body_owner: SharedSlot[Self.C]
        var selected: EffectConstruction[Self.Failure, Self.R]
        try:
            state = capture[0].try_clone()
            next_state = capture[0].try_clone()
            cleanup_state = capture[0].try_clone()
            var slot = capture[2].memory().reserve[_Invocation]()
            var recovery_run = capture[0].value().handle.run.try_clone()
            var handle = capture[0].value().handle.try_clone()._erase()
            var key, definition, version = handle^.into_parts()
            invocation = (
                slot^.initialize(_Invocation(recovery_run^, key^)).share()
            )
            _ = definition^
            _ = version
            next_invocation = invocation.try_clone()
            cleanup_invocation = invocation.try_clone()
            body_owner = capture[1].try_clone()
            selected = capture[2].try_clone()
        except error:
            return Effect[Self.Result, Self.Failure, Self.R].refused(
                error^, capture[2]._on_memory
            )
        var admission = Effect[
            Self.Admission, Self.Failure, Self.R
        ].leaf_reason_with_storage[
            Tuple[SharedSlot[Self.State], SharedSlot[_Invocation]], Self._admit
        ](
            capture[2], (state^, invocation^)
        )
        var execution = admission^.flat_map_with_storage[
            Tuple[
                SharedSlot[Self.State],
                SharedSlot[Self.C],
                SharedSlot[_Invocation],
                EffectConstruction[Self.Failure, Self.R],
            ],
            Self.Result,
            Self._next,
        ](capture[2], (next_state^, body_owner^, next_invocation^, selected^))
        return ensuring_with_storage[
            Tuple[SharedSlot[Self.State], SharedSlot[_Invocation]],
            Self.Result,
            Self.Failure,
            Self.R,
            _ResetReceipt[Self.Failure],
            Self._reset_interrupted,
        ](capture[2], execution^, (cleanup_state^, cleanup_invocation^))

    @staticmethod
    def _map_failure[
        Target: Movable & Deinitable,
        map_run: def(var Self.Error) thin -> Target,
    ](
        capture: EffectConstruction[Target, Self.R], var error: Self.Failure
    ) -> Target:
        if error.is_memory():
            return capture._on_memory(error^.take_memory())
        return map_run(error^.take_run())

    def run_mapped[
        Target: Movable & Deinitable,
        map_run: def(var Self.Error) thin -> Target,
    ](
        self,
        var run: WorkflowRunId,
        var input: Self.I,
        construction: EffectConstruction[Target, Self.R],
    ) -> Effect[Self.Result, Target, Self.R]:
        var internal: EffectConstruction[Self.Failure, Self.R]
        var selected: EffectConstruction[Target, Self.R]
        try:
            internal = EffectConstruction[Self.Failure, Self.R](
                construction.memory().try_clone(), Self.Failure.memory
            )
            selected = construction.try_clone()
        except error:
            return Effect[Self.Result, Target, Self.R].refused(
                error^, construction._on_memory
            )
        var program = self._run(run^, input^, internal)
        return program^.map_error_with_storage[
            EffectConstruction[Target, Self.R],
            Target,
            Self._map_failure[Target, map_run],
        ](construction, selected^)

    @staticmethod
    def _identity_error(var error: Self.Error) -> Self.Error:
        return error^

    def run(
        self,
        var run: WorkflowRunId,
        var input: Self.I,
        construction: EffectConstruction[Self.Error, Self.R],
    ) -> Effect[Self.Result, Self.Error, Self.R]:
        return self.run_mapped[Self.Error, Self._identity_error](
            run^, input^, construction
        )

    def execute(
        self,
        var run: WorkflowRunId,
        var input: Self.I,
        construction: EffectConstruction[Self.Error, Self.R],
    ) -> Effect[Self.Result, Self.Error, Self.R]:
        return self.run(run^, input^, construction)

    def execute_resumable(
        self,
        var run: WorkflowRunId,
        var input: Self.I,
        construction: EffectConstruction[Self.Error, Self.R],
    ) -> Effect[Self.Result, Self.Error, Self.R]:
        return self.run(run^, input^, construction)


comptime TypedWorkflowDefinition[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    BE: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    C: Movable & Deinitable,
    body: def(C, var I) thin -> Durable[Outcome[A, E], BE, R],
] = _WorkflowExecution[
    I, A, E, BE, R, C, Outcome[A, E], body, _completed_step[A, E]
]
comptime ResumableWorkflowDefinition[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    BE: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    C: Movable & Deinitable,
    body: def(C, var I) thin -> Durable[WorkflowStep[A, E], BE, R],
] = _WorkflowExecution[
    I, A, E, BE, R, C, WorkflowStep[A, E], body, _identity_step[A, E]
]
