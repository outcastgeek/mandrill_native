"""Typed child identities and cold provider coordination over the caller's R."""
from std.utils import Variant
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import Outcome, FailureReason, Defect
from std.builtin.rebind import rebind, rebind_var
from ..core.encoded import EncodedValue
from ..core.identity import _ErasedIdentity
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import MemoryError
from .identity import WorkflowRunId, WorkflowDefinitionId, WorkflowVersion
from .typed import WorkflowHandle, WorkflowHead
from .types import (
    StoredRecordedChild as _RecordedChild,
    WorkflowError,
    HasWorkflowEngine,
    StoredWorkflowHead as _RawHead,
)
from .durable import Durable
from .journal.child_values import ChildWait, ChildTerminal
from .codec import WorkflowCodecError
from .execution import (
    TypedWorkflowDefinition,
    WorkflowRunError,
    WorkflowRunResult,
)
from .definition import WorkflowDefinition
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..memory.storage import SharedSlot


@fieldwise_init
struct _Codec(Movable):
    var error: WorkflowCodecError


@fieldwise_init
struct _Engine[EE: Movable & Deinitable](Movable):
    var error: Self.EE


@fieldwise_init
struct _Run[EE: Movable & Deinitable, BE: Movable & Deinitable](Movable):
    var error: WorkflowRunError[Self.EE, Self.BE]


@fieldwise_init
struct _Mismatch(Movable):
    pass


@fieldwise_init
struct _Consumed(Movable):
    pass


struct DurableChildError[EE: Movable & Deinitable, BE: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[
        _Codec,
        _Engine[Self.EE],
        _Run[Self.EE, Self.BE],
        _Mismatch,
        _Consumed,
        MemoryError,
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
    def codec(var error: WorkflowCodecError) -> Self:
        return Self(_Codec(error^))

    @staticmethod
    def engine(var error: Self.EE) -> Self:
        return Self(_Engine[Self.EE](error^))

    @staticmethod
    def run(var error: WorkflowRunError[Self.EE, Self.BE]) -> Self:
        return Self(_Run[Self.EE, Self.BE](error^))

    @staticmethod
    def recorded_child_mismatch() -> Self:
        return Self(_Mismatch())

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Consumed())

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    def kind(self) -> Int:
        if self._arm.isa[_Codec]():
            return 1
        if self._arm.isa[_Engine[Self.EE]]():
            return 2
        if self._arm.isa[_Run[Self.EE, Self.BE]]():
            return 3
        if self._arm.isa[_Mismatch]():
            return 4
        if self._arm.isa[_Consumed]():
            return 5
        return 6


@fieldwise_init
struct RecordedChild[B: EncodedValue](Movable, UnsafeAuditedCapture):
    var handle: WorkflowHandle
    var encoded_input: Self.B

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[WorkflowRunId]()
        require_owned_capture[Self.B]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.handle.try_clone(), self.encoded_input.try_clone())

    def equals(self, other: Self) -> Bool:
        return (
            self.handle.run.equals(other.handle.run)
            and self.handle.definition.equals(other.handle.definition)
            and self.handle.version.value() == other.handle.version.value()
            and self.encoded_input.equals(other.encoded_input)
        )

    def _erase(deinit self) -> _RecordedChild[_ErasedIdentity, Self.B]:
        return _RecordedChild(self.handle^._erase(), self.encoded_input^)

    @staticmethod
    def _from_raw(
        var raw: _RecordedChild[_ErasedIdentity, Self.B]
    ) raises WorkflowError -> Self:
        var handle, input = raw^.into_parts()
        var run, definition, version = handle^.into_parts()
        if version <= 0 or version > Int(UInt32.max):
            raise WorkflowError(WorkflowError.InvalidIdentity)
        var typed_version = WorkflowVersion(UInt32(version))
        try:
            return Self(
                WorkflowHandle(
                    run^.into_stable[WorkflowRunId.RoleType, 1](),
                    definition^.into_text[WorkflowDefinitionId.RoleType, 2](),
                    typed_version,
                ),
                input^,
            )
        except error:
            raise WorkflowError(WorkflowError.InvalidIdentity)


def _check[R: HasMemory & HasWorkflowEngine]():
    comptime assert (
        R.Engine.Key == _ErasedIdentity
    ), "child engine must preserve canonical workflow identities"


def _raw_run[
    R: HasMemory & HasWorkflowEngine
](run: WorkflowRunId) raises MemoryError -> R.Engine.Key:
    _check[R]()
    return rebind_var[R.Engine.Key](
        _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](run.try_clone())
    )


@fieldwise_init
struct _Request[R: HasMemory & HasWorkflowEngine](
    Movable, UnsafeAuditedCapture
):
    var parent: WorkflowRunId
    var child: RecordedChild[Self.R.Engine.Bytes]
    var construction: EffectConstruction[Self.R.Engine.Error, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        RecordedChild[Self.R.Engine.Bytes].audit_capture()


def _link[
    R: HasMemory & HasWorkflowEngine
](request: _Request[R], mut env: R) -> Exit[
    RecordedChild[R.Engine.Bytes], R.Engine.Error
]:
    var parent: R.Engine.Key
    var child: _RecordedChild[R.Engine.Key, R.Engine.Bytes]
    try:
        parent = _raw_run[R](request.parent)
        child = rebind_var[_RecordedChild[R.Engine.Key, R.Engine.Bytes]](
            request.child.try_clone()._erase()
        )
    except error:
        return .failure(
            FailureReason[R.Engine.Error].expected(
                request.construction.capacity_error(error)
            )
        )
    var recorded: _RecordedChild[R.Engine.Key, R.Engine.Bytes]
    try:
        recorded = env.workflow_engine().link_child_now(parent, child)
    except error:
        return .failure(FailureReason[R.Engine.Error].expected(error^))
    try:
        return .success(
            RecordedChild[R.Engine.Bytes]._from_raw(
                rebind_var[_RecordedChild[_ErasedIdentity, R.Engine.Bytes]](
                    recorded^
                )
            )
        )
    except error:
        return .failure(
            FailureReason[R.Engine.Error].defected(
                Defect(error.code, "workflow child identity contract")
            )
        )


def link_child[
    R: HasMemory & HasWorkflowEngine
](
    construction: EffectConstruction[R.Engine.Error, R],
    var parent: WorkflowRunId,
    var child: RecordedChild[R.Engine.Bytes],
) -> Effect[RecordedChild[R.Engine.Bytes], R.Engine.Error, R]:
    _check[R]()
    try:
        return Effect[
            RecordedChild[R.Engine.Bytes], R.Engine.Error, R
        ].leaf_reason_with_storage[_Request[R], _link[R]](
            construction, _Request[R](parent^, child^, construction.try_clone())
        )
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _WaitRequest[R: HasMemory & HasWorkflowEngine](
    Movable, UnsafeAuditedCapture
):
    var parent: WorkflowRunId
    var child: WorkflowRunId
    var construction: EffectConstruction[Self.R.Engine.Error, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[WorkflowRunId]()


def _wait[
    R: HasMemory & HasWorkflowEngine
](request: _WaitRequest[R], mut env: R) -> Exit[
    ChildWait[ChildTerminal[R.Engine.Bytes]], R.Engine.Error
]:
    var parent: R.Engine.Key
    var child: R.Engine.Key
    try:
        parent = _raw_run[R](request.parent)
        child = _raw_run[R](request.child)
    except error:
        return .failure(
            FailureReason[R.Engine.Error].expected(
                request.construction.capacity_error(error)
            )
        )
    try:
        return .success(env.workflow_engine().wait_child_now(parent, child))
    except error:
        return .failure(FailureReason[R.Engine.Error].expected(error^))


def wait_child[
    R: HasMemory & HasWorkflowEngine
](
    construction: EffectConstruction[R.Engine.Error, R],
    var parent: WorkflowRunId,
    var child: WorkflowRunId,
) -> Effect[ChildWait[ChildTerminal[R.Engine.Bytes]], R.Engine.Error, R]:
    _check[R]()
    try:
        return Effect[
            ChildWait[ChildTerminal[R.Engine.Bytes]], R.Engine.Error, R
        ].leaf_reason_with_storage[_WaitRequest[R], _wait[R]](
            construction,
            _WaitRequest[R](parent^, child^, construction.try_clone()),
        )
    except error:
        return .construction_refused(construction, error^)


def _start[
    R: HasMemory & HasWorkflowEngine
](
    request: Tuple[
        RecordedChild[R.Engine.Bytes], EffectConstruction[R.Engine.Error, R]
    ],
    mut env: R,
) -> Exit[WorkflowHead[R.Engine.Bytes], R.Engine.Error]:
    var child: _RecordedChild[R.Engine.Key, R.Engine.Bytes]
    try:
        child = rebind_var[_RecordedChild[R.Engine.Key, R.Engine.Bytes]](
            request[0].try_clone()._erase()
        )
    except error:
        return .failure(
            FailureReason[R.Engine.Error].expected(
                request[1].capacity_error(error)
            )
        )
    var started: _RawHead[R.Engine.Key, R.Engine.Bytes]
    try:
        started = env.workflow_engine().start_now(
            child.handle, child.encoded_input
        )
    except error:
        return .failure(FailureReason[R.Engine.Error].expected(error^))
    try:
        return .success(
            WorkflowHead[R.Engine.Bytes]._from_raw(
                rebind_var[_RawHead[_ErasedIdentity, R.Engine.Bytes]](started^)
            )
        )
    except error:
        return .failure(
            FailureReason[R.Engine.Error].defected(
                Defect(error.code, "workflow child identity contract")
            )
        )


def start_child[
    R: HasMemory & HasWorkflowEngine
](
    construction: EffectConstruction[R.Engine.Error, R],
    var child: RecordedChild[R.Engine.Bytes],
) -> Effect[WorkflowHead[R.Engine.Bytes], R.Engine.Error, R]:
    _check[R]()
    try:
        return Effect[
            WorkflowHead[R.Engine.Bytes], R.Engine.Error, R
        ].leaf_reason_with_storage[
            Tuple[
                RecordedChild[R.Engine.Bytes],
                EffectConstruction[R.Engine.Error, R],
            ],
            _start[R],
        ](
            construction, (child^, construction.try_clone())
        )
    except error:
        return .construction_refused(construction, error^)


def _cancel[
    R: HasMemory & HasWorkflowEngine
](
    request: Tuple[WorkflowRunId, EffectConstruction[R.Engine.Error, R]],
    mut env: R,
) -> Exit[Int, R.Engine.Error]:
    var parent: R.Engine.Key
    try:
        parent = _raw_run[R](request[0])
    except error:
        return .failure(
            FailureReason[R.Engine.Error].expected(
                request[1].capacity_error(error)
            )
        )
    try:
        return .success(env.workflow_engine().cancel_now(parent))
    except error:
        return .failure(FailureReason[R.Engine.Error].expected(error^))


def cancel_children[
    R: HasMemory & HasWorkflowEngine
](
    construction: EffectConstruction[R.Engine.Error, R],
    var parent: WorkflowRunId,
) -> Effect[Int, R.Engine.Error, R]:
    _check[R]()
    try:
        return Effect[Int, R.Engine.Error, R].leaf_reason_with_storage[
            Tuple[WorkflowRunId, EffectConstruction[R.Engine.Error, R]],
            _cancel[R],
        ](construction, (parent^, construction.try_clone()))
    except error:
        return .construction_refused(construction, error^)


struct _ChildState[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    BE: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    C: Movable & Deinitable,
    body: def(C, var I) thin -> Durable[Outcome[A, E], BE, R],
](Movable, UnsafeAuditedCapture):
    comptime Executable = TypedWorkflowDefinition[
        Self.I, Self.A, Self.E, Self.BE, Self.R, Self.C, Self.body
    ]
    comptime Error = DurableChildError[Self.R.Engine.Error, Self.BE]
    var executable: Self.Executable
    var parent: WorkflowRunId
    var child: WorkflowRunId
    var input: Optional[Self.I]
    var gate: BlockingSpinLock
    var construction: EffectConstruction[Self.Error, Self.R]

    def __init__(
        out self,
        var executable: Self.Executable,
        var parent: WorkflowRunId,
        var child: WorkflowRunId,
        var input: Self.I,
        var construction: EffectConstruction[Self.Error, Self.R],
    ):
        self.executable = executable^
        self.parent = parent^
        self.child = child^
        self.input = input^
        self.gate = BlockingSpinLock()
        self.construction = construction^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.I]()
        Self.Executable.audit_capture()

    @staticmethod
    def encode_link(
        state: SharedSlot[Self], mut env: Self.R
    ) -> Exit[NoneType, Self.Error]:
        var pointer = state._unsafe_mut_pointer()
        var encoded: type_of(
            pointer[].executable.definition.encode_input_bytes(
                pointer[].input.value()
            )
        )
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            if not pointer[].input:
                return .failure(
                    FailureReason[Self.Error].expected(
                        Self.Error.input_consumed()
                    )
                )
            try:
                encoded = pointer[].executable.definition.encode_input_bytes(
                    pointer[].input.value()
                )
            except error:
                return .failure(
                    FailureReason[Self.Error].expected(Self.Error.codec(error^))
                )
        var parent: Self.R.Engine.Key
        var expected: _RecordedChild[Self.R.Engine.Key, Self.R.Engine.Bytes]
        try:
            parent = _raw_run[Self.R](pointer[].parent)
            var handle = WorkflowHandle(
                pointer[].child.try_clone(),
                pointer[].executable.definition.id.try_clone(),
                pointer[].executable.definition.version,
            )
            var typed = RecordedChild[Self.R.Engine.Bytes](
                handle^, rebind_var[Self.R.Engine.Bytes](encoded^)
            )
            expected = rebind_var[
                _RecordedChild[Self.R.Engine.Key, Self.R.Engine.Bytes]
            ](typed^._erase())
        except error:
            return .failure(
                FailureReason[Self.Error].expected(
                    pointer[].construction.capacity_error(error)
                )
            )
        var recorded: _RecordedChild[Self.R.Engine.Key, Self.R.Engine.Bytes]
        try:
            recorded = env.workflow_engine().link_child_now(parent, expected)
        except error:
            return .failure(
                FailureReason[Self.Error].expected(Self.Error.engine(error^))
            )
        if not recorded.equals(expected):
            return .failure(
                FailureReason[Self.Error].expected(
                    Self.Error.recorded_child_mismatch()
                )
            )
        return .success(None)

    @staticmethod
    def map_run(
        var error: WorkflowRunError[Self.R.Engine.Error, Self.BE]
    ) -> Self.Error:
        return Self.Error.run(error^)

    @staticmethod
    def execute(
        state: SharedSlot[Self], var unused: NoneType, mut env: Self.R
    ) -> Effect[WorkflowRunResult[Self.A, Self.E], Self.Error, Self.R]:
        var pointer = state._unsafe_mut_pointer()
        var run: WorkflowRunId
        try:
            run = pointer[].child.try_clone()
        except error:
            return .construction_refused(pointer[].construction, error^)
        var input: Optional[Self.I] = None
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            if pointer[].input:
                input = pointer[].input.take()
        if not input:
            return .from_result_once_with_storage(
                pointer[].construction,
                Outcome[WorkflowRunResult[Self.A, Self.E], Self.Error].failure(
                    Self.Error.input_consumed()
                ),
            )
        return pointer[].executable.run_mapped[Self.Error, Self.map_run](
            run^, input.take(), pointer[].construction
        )


struct DurableChild:
    @staticmethod
    def wait[
        R: HasMemory & HasWorkflowEngine
    ](
        construction: EffectConstruction[R.Engine.Error, R],
        var parent: WorkflowRunId,
        var child: WorkflowRunId,
    ) -> Durable[ChildWait[ChildTerminal[R.Engine.Bytes]], R.Engine.Error, R]:
        return Durable[
            ChildWait[ChildTerminal[R.Engine.Bytes]], R.Engine.Error, R
        ]._from_effect(wait_child[R](construction, parent^, child^))

    @staticmethod
    def run[
        I: Movable & Deinitable,
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        BE: Movable & Deinitable,
        R: HasMemory & HasWorkflowEngine,
        C: Movable & Deinitable,
        body: def(C, var I) thin -> Durable[Outcome[A, E], BE, R],
    ](
        construction: EffectConstruction[
            DurableChildError[R.Engine.Error, BE], R
        ],
        var parent: WorkflowRunId,
        var child: WorkflowRunId,
        var definition: WorkflowDefinition[I, A, E],
        var input: I,
        var capture: C,
    ) -> Durable[
        WorkflowRunResult[A, E], DurableChildError[R.Engine.Error, BE], R
    ]:
        comptime State = _ChildState[I, A, E, BE, R, C, body]
        comptime Result = WorkflowRunResult[A, E]
        comptime Error = DurableChildError[R.Engine.Error, BE]
        _check[R]()
        comptime assert R.Engine.Bytes == type_of(
            definition.compatibility
        ), "child execution must preserve canonical encoded bytes"
        try:
            var executable = State.Executable.new(
                definition^, capture^, construction.memory()
            )
            var owner = construction.memory().reserve[State]()
            var state = (
                owner
                ^.initialize(
                    State(
                        executable^,
                        parent^,
                        child^,
                        input^,
                        construction.try_clone(),
                    )
                ).share()
            )
            var next = state.try_clone()
            var linked = Effect[NoneType, Error, R].leaf_reason_with_storage[
                SharedSlot[State], State.encode_link
            ](construction, state^)
            return Durable[Result, Error, R]._from_effect(
                linked
                ^.flat_map_with_storage[
                    SharedSlot[State], Result, State.execute
                ](construction, next^)
            )
        except error:
            return Durable[Result, Error, R]._from_effect(
                Effect[Result, Error, R].construction_refused(
                    construction, error^
                )
            )
