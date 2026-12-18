"""Typed compensation definitions and lossless failure alternatives.

Journal integration must register before the external body and confirm the exact
completion record before returning its retained result. No backend is implied by
these registered definitions.
"""
from std.utils import Variant
from ..core.outcome import Outcome, Finalization
from ..core.defect import Defect
from ..core.encoded import EncodedBytes
from ..memory.storage import PreparedMemory, MemoryError
from ..schema import JsonValue, ParseLimits
from ..schema.codec_parts.boxed import BoxedPureCodec
from .identity import WorkflowCompensationId
from .types import EncodedWorkflowOutcome, WorkflowError
from .codec import WorkflowCodecError, encode_json, decode_json


@fieldwise_init
struct _Engine[T: Movable & Deinitable](Movable):
    var value: Self.T


@fieldwise_init
struct _Body[T: Movable & Deinitable](Movable):
    var value: Self.T


@fieldwise_init
struct _Codec(Movable):
    var value: WorkflowCodecError


@fieldwise_init
struct _Uncertain[T: Movable & Deinitable](Movable):
    var identity: WorkflowCompensationId
    var source: Self.T


@fieldwise_init
struct _Mismatch(Movable):
    pass


@fieldwise_init
struct _Consumed(Movable):
    pass


struct CompensationRunError[
    EngineError: Movable & Deinitable, BodyError: Movable & Deinitable
](Movable):
    comptime Arms = Variant[
        _Engine[Self.EngineError],
        _Body[Self.BodyError],
        _Codec,
        _Uncertain[Self.EngineError],
        _Mismatch,
        _Consumed,
    ]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    def engine(var error: Self.EngineError) -> Self:
        return Self(Self.Arms(_Engine[Self.EngineError](error^)))

    @staticmethod
    def body(var error: Self.BodyError) -> Self:
        return Self(Self.Arms(_Body[Self.BodyError](error^)))

    @staticmethod
    def codec(var error: WorkflowCodecError) -> Self:
        return Self(Self.Arms(_Codec(error^)))

    @staticmethod
    def uncertain_completion(
        var identity: WorkflowCompensationId, var source: Self.EngineError
    ) -> Self:
        return Self(Self.Arms(_Uncertain[Self.EngineError](identity^, source^)))

    @staticmethod
    def recorded_compensation_mismatch() -> Self:
        return Self(Self.Arms(_Mismatch()))

    @staticmethod
    def input_consumed() -> Self:
        return Self(Self.Arms(_Consumed()))

    def kind(self) -> Int:
        if self._arm.isa[_Engine[Self.EngineError]]():
            return 0
        if self._arm.isa[_Body[Self.BodyError]]():
            return 1
        if self._arm.isa[_Codec]():
            return 2
        if self._arm.isa[_Uncertain[Self.EngineError]]():
            return 3
        if self._arm.isa[_Mismatch]():
            return 4
        return 5

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


@fieldwise_init
struct _Original[O: Movable & Deinitable](Movable):
    var original: Self.O


@fieldwise_init
struct _WithDomain[O: Movable & Deinitable, D: Movable & Deinitable](Movable):
    var original: Self.O
    var compensation: Self.D


@fieldwise_init
struct _WithExecution[O: Movable & Deinitable, X: Movable & Deinitable](
    Movable
):
    var original: Self.O
    var compensation: Self.X


@fieldwise_init
struct _WithDefect[O: Movable & Deinitable](Movable):
    var original: Self.O
    var defect: Defect


@fieldwise_init
struct _WithInterruption[O: Movable & Deinitable](Movable):
    var original: Self.O


@fieldwise_init
struct _WithFinalization[O: Movable & Deinitable, X: Movable & Deinitable](
    Movable
):
    var original: Self.O
    var details: Finalization[Self.X]


struct CompensatedFailure[
    Original: Movable & Deinitable,
    DomainError: Movable & Deinitable,
    EngineError: Movable & Deinitable,
    BodyError: Movable & Deinitable,
](Movable):
    comptime RunError = CompensationRunError[Self.EngineError, Self.BodyError]
    comptime Arms = Variant[
        _Original[Self.Original],
        _WithDomain[Self.Original, Self.DomainError],
        _WithExecution[Self.Original, Self.RunError],
        _WithDefect[Self.Original],
        _WithInterruption[Self.Original],
        _WithFinalization[Self.Original, Self.RunError],
        _Consumed,
    ]
    var _arm: Self.Arms

    def __init__(out self, var arm: Self.Arms):
        self._arm = arm^

    @staticmethod
    def original(var value: Self.Original) -> Self:
        return Self(Self.Arms(_Original[Self.Original](value^)))

    @staticmethod
    def original_and_domain(
        var original: Self.Original, var compensation: Self.DomainError
    ) -> Self:
        return Self(
            Self.Arms(
                _WithDomain[Self.Original, Self.DomainError](
                    original^, compensation^
                )
            )
        )

    @staticmethod
    def original_and_execution(
        var original: Self.Original, var compensation: Self.RunError
    ) -> Self:
        return Self(
            Self.Arms(
                _WithExecution[Self.Original, Self.RunError](
                    original^, compensation^
                )
            )
        )

    @staticmethod
    def original_and_defect(
        var original: Self.Original, var defect: Defect
    ) -> Self:
        return Self(Self.Arms(_WithDefect[Self.Original](original^, defect^)))

    @staticmethod
    def original_and_interruption(var original: Self.Original) -> Self:
        return Self(Self.Arms(_WithInterruption[Self.Original](original^)))

    @staticmethod
    def original_and_finalization(
        var original: Self.Original, var details: Finalization[Self.RunError]
    ) -> Self:
        return Self(
            Self.Arms(
                _WithFinalization[Self.Original, Self.RunError](
                    original^, details^
                )
            )
        )

    @staticmethod
    def input_consumed() -> Self:
        return Self(Self.Arms(_Consumed()))

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


struct WorkflowCompensation[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable
):
    var identity: WorkflowCompensationId
    var order: UInt32
    var success: BoxedPureCodec[Self.A, JsonValue]
    var error: BoxedPureCodec[Self.E, JsonValue]
    var limits: ParseLimits

    def __init__(
        out self,
        var identity: WorkflowCompensationId,
        order: UInt32,
        var success: BoxedPureCodec[Self.A, JsonValue],
        var error: BoxedPureCodec[Self.E, JsonValue],
        limits: ParseLimits,
    ) raises WorkflowError:
        if order == 0:
            raise WorkflowError(WorkflowError.InvalidIdentity)
        self.identity = identity^
        self.order = order
        self.success = success^
        self.error = error^
        self.limits = limits

    def try_clone(self) raises MemoryError -> Self:
        var identity = self.identity.try_clone()
        var success = self.success.try_clone()
        var error = self.error.try_clone()
        try:
            return Self(identity^, self.order, success^, error^, self.limits)
        except invalid:
            raise MemoryError(MemoryError.InvalidLayout)

    def encode(
        self, result: Outcome[Self.A, Self.E], controls: PreparedMemory
    ) raises WorkflowCodecError -> EncodedWorkflowOutcome[EncodedBytes]:
        from ..core.outcome import _Success, _Failure

        var json: JsonValue
        from .types import WorkflowOutcomeKind

        var kind: WorkflowOutcomeKind
        try:
            if result.is_success():
                json = self.success.encode_unconfigured(
                    result._arm[_Success[Self.A]].value
                )
                kind = WorkflowOutcomeKind.Succeeded
            else:
                json = self.error.encode_unconfigured(
                    result._arm[_Failure[Self.E]].error
                )
                kind = WorkflowOutcomeKind.Failed
        except issue:
            raise WorkflowCodecError.schema(issue^)
        return EncodedWorkflowOutcome(
            kind, encode_json(json, self.limits, controls)
        )

    def decode(
        self,
        outcome: EncodedWorkflowOutcome[EncodedBytes],
        controls: PreparedMemory,
    ) raises WorkflowCodecError -> Outcome[Self.A, Self.E]:
        var value = decode_json(
            outcome.payload.as_span(), self.limits, controls
        )
        try:
            if outcome.kind == EncodedWorkflowOutcome[EncodedBytes].Succeeded:
                return Outcome[Self.A, Self.E].success(
                    self.success.decode_unconfigured(value)
                )
            return Outcome[Self.A, Self.E].failure(
                self.error.decode_unconfigured(value)
            )
        except issue:
            raise WorkflowCodecError.schema(issue^)


from ..core.computation import (
    Effect,
    EffectConstruction,
    Exit,
    _GraphState,
    _Node,
    _Transition,
    _typed_transition,
)
from ..core.outcome import FailureReason
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.identity import _ErasedIdentity
from ..memory.storage import HasMemory, ErasedLease, SharedSlot
from ..runtime.poll import RunContext, ComposedOperation
from .types import HasWorkflowEngine
from .identity import WorkflowRunId
from std.builtin.rebind import rebind_var


@fieldwise_init
struct _Invocation[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    Body: def(var WorkflowCompensationId) -> Effect[Outcome[A, E], B, R],
](Movable, UnsafeAuditedCapture):
    var definition: WorkflowCompensation[Self.A, Self.E]
    var run: WorkflowRunId
    var body: SharedSlot[Self.Body]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Body]()
        require_owned_capture[WorkflowCompensation[Self.A, Self.E]]()
        require_owned_capture[WorkflowRunId]()


@fieldwise_init
struct _Completion[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var definition: WorkflowCompensation[Self.A, Self.E]
    var run: WorkflowRunId


def _body_error[
    B: Movable & Deinitable, X: Movable & Deinitable
](unused: NoneType, var error: B) -> CompensationRunError[X, B]:
    return CompensationRunError[X, B].body(error^)


def _finish[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> CompensationRunError[R.Engine.Error, B],
](
    capture: Pointer[UInt8, MutUnsafeUntrackedOrigin],
    var input: Optional[ErasedLease],
    var admission: Optional[ErasedLease],
    mut env: R,
    mut context: RunContext,
    fallback: Optional[PreparedMemory],
) -> _Transition:
    comptime assert (
        R.Engine.Key == _ErasedIdentity
    ), "checked typed workflow identity"
    comptime assert (
        R.Engine.Bytes == EncodedBytes
    ), "canonical JSON bytes carrier"
    comptime Value = Outcome[A, E]
    comptime ErrorType = CompensationRunError[R.Engine.Error, B]
    if not input:
        return _typed_transition[Value, ErrorType](
            None, None, MemoryError(MemoryError.InvalidLayout), None
        )
    var owner = input.take()
    var cell = owner._unsafe_data().unsafe_bitcast[Exit[Value, ErrorType]]()
    if cell[].is_failure():
        return _typed_transition[Value, ErrorType](owner^, None, None, None)
    var source = cell.unsafe_take_pointee()
    var request = capture.unsafe_bitcast[_Completion[A, E]]()
    var result: Exit[Value, ErrorType]
    try:
        var value = source^.take()
        var encoded: EncodedWorkflowOutcome[EncodedBytes]
        try:
            encoded = request[].definition.encode(value, env.memory())
        except error:
            result = Exit[Value, ErrorType].failure(
                FailureReason[ErrorType].expected(ErrorType.codec(error^))
            )
            cell.unsafe_write(result^)
            return _typed_transition[Value, ErrorType](owner^, None, None, None)
        var raw_run: R.Engine.Key
        var raw_identity: R.Engine.Key
        var uncertain: WorkflowCompensationId
        try:
            raw_run = rebind_var[R.Engine.Key](
                _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](
                    request[].run.try_clone()
                )
            )
            raw_identity = rebind_var[R.Engine.Key](
                _ErasedIdentity.from_stable[WorkflowCompensationId.RoleType, 6](
                    request[].definition.identity.try_clone()
                )
            )
            uncertain = request[].definition.identity.try_clone()
        except memory:
            result = Exit[Value, ErrorType].failure(
                FailureReason[ErrorType].expected(on_memory(memory))
            )
            cell.unsafe_write(result^)
            return _typed_transition[Value, ErrorType](owner^, None, None, None)
        try:
            var stored = env.workflow_engine().finish_compensation_now(
                raw_run,
                raw_identity,
                rebind_var[
                    Pointer[
                        EncodedWorkflowOutcome[R.Engine.Bytes],
                        origin_of(encoded),
                    ]
                ](Pointer(to=encoded))[],
            )
            if (
                not stored.identity.equals(raw_identity)
                or stored.order != Int(request[].definition.order)
                or not stored.state.outcome()
                or not stored.state.outcome()
                .value()
                .equals(
                    rebind_var[
                        Pointer[
                            EncodedWorkflowOutcome[R.Engine.Bytes],
                            origin_of(encoded),
                        ]
                    ](Pointer(to=encoded))[]
                )
            ):
                result = Exit[Value, ErrorType].failure(
                    FailureReason[ErrorType].expected(
                        ErrorType.recorded_compensation_mismatch()
                    )
                )
            else:
                result = Exit[Value, ErrorType].success(value^)
        except error:
            result = Exit[Value, ErrorType].failure(
                FailureReason[ErrorType].expected(
                    ErrorType.uncertain_completion(uncertain^, error^)
                )
            )
    except reason:
        result = Exit[Value, ErrorType].failure(reason^)
    cell.unsafe_write(result^)
    return _typed_transition[Value, ErrorType](owner^, None, None, None)


def _start_compensation[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    Body: def(var WorkflowCompensationId) -> Effect[Outcome[A, E], B, R],
    on_memory: def(MemoryError) thin -> CompensationRunError[R.Engine.Error, B],
](request: _Invocation[A, E, B, R, Body], mut env: R) -> Effect[
    Outcome[A, E], CompensationRunError[R.Engine.Error, B], R
]:
    comptime ErrorType = CompensationRunError[R.Engine.Error, B]
    comptime Program = Effect[Outcome[A, E], ErrorType, R]
    comptime assert (
        R.Engine.Key == _ErasedIdentity
    ), "compensation requires checked typed workflow identities"
    comptime assert (
        R.Engine.Bytes == EncodedBytes
    ), "compensation uses the canonical JSON bytes carrier"
    var run: R.Engine.Key
    var identity: R.Engine.Key
    try:
        run = rebind_var[R.Engine.Key](
            _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](
                request.run.try_clone()
            )
        )
        identity = rebind_var[R.Engine.Key](
            _ErasedIdentity.from_stable[WorkflowCompensationId.RoleType, 6](
                request.definition.identity.try_clone()
            )
        )
    except error:
        return Program.refused(error^, on_memory)
    try:
        var registered = env.workflow_engine().register_compensation_now(
            run, identity, Int(request.definition.order)
        )
        if not registered.identity.equals(identity) or registered.order != Int(
            request.definition.order
        ):
            return Program.fail_once[on_memory](
                ErrorType.recorded_compensation_mismatch(), env.memory()
            )
        if registered.state.outcome():
            try:
                return Program.succeed_once[on_memory](
                    request.definition.decode(
                        rebind_var[
                            Pointer[
                                EncodedWorkflowOutcome[EncodedBytes],
                                origin_of(registered),
                            ]
                        ](Pointer(to=registered.state.outcome().value()))[],
                        env.memory(),
                    ),
                    env.memory(),
                )
            except error:
                return Program.fail_once[on_memory](
                    ErrorType.codec(error^), env.memory()
                )
    except error:
        return Program.fail_once[on_memory](
            ErrorType.engine(error^), env.memory()
        )
    try:
        var node_slot = env.memory().reserve[_Node[R]]()
        var captured = env.memory().reserve[_Completion[A, E]]()
        var retained = _Completion[A, E](
            request.definition.try_clone(), request.run.try_clone()
        )
        var record = captured^.initialize(retained^)._unsafe_erase()
        var body_identity = request.definition.identity.try_clone()
        var construction = EffectConstruction[ErrorType, R](
            env.memory().try_clone(), on_memory
        )
        var body = Effect[Outcome[A, E], B, R].pending_reason_unclassified[
            _BodyRecipe[A, E, B, R, Body],
            _OriginalBody[A, E, B, R],
            _start_body[A, E, B, R, Body],
        ](
            _BodyRecipe[A, E, B, R, Body](
                request.body.try_clone(), body_identity^
            ),
            env.memory(),
        )
        var result = body^.map_error_with_storage[
            NoneType, ErrorType, _body_error[B, R.Engine.Error]
        ](construction, None)
        result._materialize(env.memory())
        if result._refusal:
            return result^
        var node = (
            node_slot
            ^.initialize(
                _Node[R](
                    record^,
                    _finish[A, E, B, R, on_memory],
                    None,
                    False,
                    None,
                    0,
                    Program._validate_output_layout,
                )
            )._unsafe_erase()
        )
        var tail = node._unsafe_data().unsafe_bitcast[_Node[R]]()
        if result._unsafe_tail:
            result._unsafe_tail.value()[].next = node^
        else:
            result._unsafe_head = node^
        result._unsafe_tail = tail
        return result^
    except memory:
        return Program.refused(memory^, on_memory)


def _run_compensation[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    Body: def(var WorkflowCompensationId) -> Effect[Outcome[A, E], B, R],
    on_memory: def(MemoryError) thin -> CompensationRunError[R.Engine.Error, B],
](
    var definition: WorkflowCompensation[A, E],
    var identity: WorkflowRunId,
    var body: Body,
    mut construction: PreparedMemory,
) -> Effect[Outcome[A, E], CompensationRunError[R.Engine.Error, B], R]:
    """Cold registration, replay or body invocation followed by exact acknowledgement.
    """
    try:
        var held = construction.reserve[Body]().initialize(body^).share()
        return Effect[
            Outcome[A, E], CompensationRunError[R.Engine.Error, B], R
        ].defer[
            _Invocation[A, E, B, R, Body],
            _start_compensation[A, E, B, R, Body, on_memory],
            on_memory,
        ](
            _Invocation[A, E, B, R, Body](definition^, identity^, held^),
            construction,
        )
    except error:
        return .refused(error^, on_memory)


@fieldwise_init
struct _BodyRecipe[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
    Body: def(var WorkflowCompensationId) -> Effect[Outcome[A, E], B, R],
](Movable):
    var factory: SharedSlot[Self.Body]
    var identity: WorkflowCompensationId


struct _OriginalBody[
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    BodyError: Movable & Deinitable,
    R: HasMemory,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = Outcome[Self.Value, Self.Domain]
    comptime E = FailureReason[Self.BodyError]
    var program: Effect[Self.A, Self.BodyError, Self.R]
    var graph: _GraphState[Self.A, Self.BodyError, Self.R]
    var environment: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var loss: RunContext
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Private pending cursor pins original R until graph/context retirement.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.BodyError]()

    def __init__(
        out self,
        var program: Effect[Self.A, Self.BodyError, Self.R],
        environment: Pointer[Self.R, MutUnsafeUntrackedOrigin],
        var loss: RunContext,
    ):
        self.program = program^
        self.graph = _GraphState[Self.A, Self.BodyError, Self.R]()
        self.environment = environment
        self.loss = loss^
        self.done = False

    def __deinit__(deinit self):
        _ = self.graph^
        _ = self.loss^
        _ = self.program^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        var result = self.graph._unsafe_poll(
            self.program, self.environment[], context
        )
        if not result:
            return None
        self.done = True
        self.graph = _GraphState[Self.A, Self.BodyError, Self.R]()
        context._preserve_terminal_success = True
        return result.take()

    def request_interrupt(mut self):
        self.graph._request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        from ..core.defect import LibraryDefect

        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        var result: Optional[Exit[Self.A, Self.BodyError]] = None
        if not self.done and self.graph._unsafe_started:
            self.loss.cancellation_requested = True
            result = self.graph._settle_driver_loss_exit(
                self.program, self.environment[], self.loss
            )
        self.done = True
        self.graph = _GraphState[Self.A, Self.BodyError, Self.R]()
        if result:
            return result.take()
        return .failure(self.driver_lost())


def _start_body[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
    Body: def(var WorkflowCompensationId) -> Effect[Outcome[A, E], B, R],
](
    recipe: _BodyRecipe[A, E, B, R, Body], mut env: R, context: RunContext
) raises MemoryError -> _OriginalBody[A, E, B, R]:
    # All enclosing mapper/output/continuation admission precedes this factory.
    var loss = RunContext()
    loss.mask_depth = context.mask_depth
    loss.trace = context.trace.try_clone()
    if context._work_frames:
        loss._work_frames = context._work_frames.value().try_clone()
    if context._cleanup_frames:
        loss._cleanup_frames = context._cleanup_frames.value().try_clone()
    if context._root_cancellations:
        loss._root_cancellations = (
            context._root_cancellations.value().try_clone()
        )
    if context._child_cancellations:
        loss._child_cancellations = (
            context._child_cancellations.value().try_clone()
        )
    var identity = recipe.identity.try_clone()
    var program = recipe.factory.value()(identity^)
    return _OriginalBody[A, E, B, R](
        program^,
        Pointer[R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        ),
        loss^,
    )


from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..memory.storage import Reservation
from ..core.outcome import Refusal


@fieldwise_init
struct _FailureState[
    Original: Movable & Deinitable, RunError: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var original: Optional[Self.Original]
    var rejected: Optional[
        Reservation[Tuple[Self.Original, FailureReason[Self.RunError]]]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Original]()
        require_owned_capture[Self.RunError]()


def _compensated[
    Original: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    X: Movable & Deinitable,
    B: Movable & Deinitable,
](
    state: SharedSlot[_FailureState[Original, CompensationRunError[X, B]]],
    var result: Exit[Outcome[A, E], CompensationRunError[X, B]],
) -> Exit[NoneType, CompensatedFailure[Original, E, X, B]]:
    comptime Failure = CompensatedFailure[Original, E, X, B]
    comptime RunError = CompensationRunError[X, B]
    var original: Optional[Original] = None
    var rejected: Optional[
        Reservation[Tuple[Original, FailureReason[RunError]]]
    ] = None
    var pointer = state._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].original:
            original = pointer[].original.take()
        if pointer[].rejected:
            rejected = pointer[].rejected.take()
    if not original:
        return .failure(
            FailureReason[Failure].expected(Failure.input_consumed())
        )
    var reason: FailureReason[RunError]
    try:
        var outcome = result^.take()
        try:
            _ = outcome^.take()
            return .failure(
                FailureReason[Failure].expected(
                    Failure.original(original.take())
                )
            )
        except domain:
            return .failure(
                FailureReason[Failure].expected(
                    Failure.original_and_domain(original.take(), domain^)
                )
            )
    except failed:
        reason = failed^
    if reason.is_expected():
        try:
            var execution = reason^.take_expected()
            return .failure(
                FailureReason[Failure].expected(
                    Failure.original_and_execution(original.take(), execution^)
                )
            )
        except unchanged:
            reason = unchanged^
    if reason.is_interrupted():
        return .failure(
            FailureReason[Failure].expected(
                Failure.original_and_interruption(original.take())
            )
        )
    try:
        var defect = reason^.take_defect()
        return .failure(
            FailureReason[Failure].expected(
                Failure.original_and_defect(original.take(), defect^)
            )
        )
    except unchanged:
        reason = unchanged^
    try:
        var details = reason^.take_finalization()
        return .failure(
            FailureReason[Failure].expected(
                Failure.original_and_finalization(original.take(), details^)
            )
        )
    except unchanged:
        reason = unchanged^
    # Bare native infrastructure reasons have no Rust application-error arm.
    # Preserve both the original and entire unchanged reason in preadmitted
    # custody; no application error is fabricated and no ordered cause is lost.
    var preserved = (
        rejected.take().initialize((original.take(), reason^))._unsafe_erase()
    )
    return .failure(
        FailureReason[Failure].refused(
            Refusal.with_source_cause(0, 0, 0, unsafe_source=preserved^)
        )
    )


def _on_failure[
    Original: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    Body: def(var WorkflowCompensationId) -> Effect[Outcome[A, E], B, R],
    on_run_memory: def(MemoryError) thin -> CompensationRunError[
        R.Engine.Error, B
    ],
    on_memory: def(MemoryError) thin -> CompensatedFailure[
        Original, E, R.Engine.Error, B
    ],
](
    var definition: WorkflowCompensation[A, E],
    var original: Original,
    var identity: WorkflowRunId,
    var body: Body,
    mut construction: PreparedMemory,
) -> Effect[NoneType, CompensatedFailure[Original, E, R.Engine.Error, B], R]:
    comptime RunError = CompensationRunError[R.Engine.Error, B]
    comptime Failure = CompensatedFailure[Original, E, R.Engine.Error, B]
    try:
        var reserve = construction.reserve[
            Tuple[Original, FailureReason[RunError]]
        ]()
        var state = (
            construction.reserve[_FailureState[Original, RunError]]()
            .initialize(
                _FailureState[Original, RunError](
                    BlockingSpinLock(), Optional(original^), Optional(reserve^)
                )
            )
            .share()
        )
        var target = EffectConstruction[Failure, R](
            construction.try_clone(), on_memory
        )
        var compensation = _run_compensation[A, E, B, R, Body, on_run_memory](
            definition^, identity^, body^, construction
        )
        return compensation^.fold_exit_with_storage[
            SharedSlot[_FailureState[Original, RunError]],
            NoneType,
            Failure,
            _compensated[Original, A, E, R.Engine.Error, B],
        ](target, state^)
    except error:
        return .refused(error^, on_memory)


__extension WorkflowCompensation:
    def run[
        B: Movable & Deinitable,
        R: HasMemory & HasWorkflowEngine,
        Body: def(var WorkflowCompensationId) -> Effect[
            Outcome[Self.A, Self.E], B, R
        ],
        on_memory: def(MemoryError) thin -> CompensationRunError[
            R.Engine.Error, B
        ],
    ](
        self,
        var identity: WorkflowRunId,
        var body: Body,
        mut construction: PreparedMemory,
    ) -> Effect[
        Outcome[Self.A, Self.E], CompensationRunError[R.Engine.Error, B], R
    ]:
        try:
            var description = self.try_clone()
            return _run_compensation[Self.A, Self.E, B, R, Body, on_memory](
                description^, identity^, body^, construction
            )
        except error:
            return .refused(error^, on_memory)

    def on_failure[
        Original: Movable & Deinitable,
        B: Movable & Deinitable,
        R: HasMemory & HasWorkflowEngine,
        Body: def(var WorkflowCompensationId) -> Effect[
            Outcome[Self.A, Self.E], B, R
        ],
        on_run_memory: def(MemoryError) thin -> CompensationRunError[
            R.Engine.Error, B
        ],
        on_memory: def(MemoryError) thin -> CompensatedFailure[
            Original, Self.E, R.Engine.Error, B
        ],
    ](
        self,
        var original: Original,
        var identity: WorkflowRunId,
        var body: Body,
        mut construction: PreparedMemory,
    ) -> Effect[
        NoneType, CompensatedFailure[Original, Self.E, R.Engine.Error, B], R
    ]:
        try:
            var description = self.try_clone()
            return _on_failure[
                Original, Self.A, Self.E, B, R, Body, on_run_memory, on_memory
            ](description^, original^, identity^, body^, construction)
        except error:
            return .refused(error^, on_memory)


def run[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    Body: def(var WorkflowCompensationId) -> Effect[Outcome[A, E], B, R],
    on_memory: def(MemoryError) thin -> CompensationRunError[R.Engine.Error, B],
](
    var definition: WorkflowCompensation[A, E],
    var identity: WorkflowRunId,
    var body: Body,
    mut construction: PreparedMemory,
) -> Effect[Outcome[A, E], CompensationRunError[R.Engine.Error, B], R]:
    return _run_compensation[A, E, B, R, Body, on_memory](
        definition^, identity^, body^, construction
    )


def on_failure[
    Original: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    Body: def(var WorkflowCompensationId) -> Effect[Outcome[A, E], B, R],
    on_run_memory: def(MemoryError) thin -> CompensationRunError[
        R.Engine.Error, B
    ],
    on_memory: def(MemoryError) thin -> CompensatedFailure[
        Original, E, R.Engine.Error, B
    ],
](
    var definition: WorkflowCompensation[A, E],
    var original: Original,
    var identity: WorkflowRunId,
    var body: Body,
    mut construction: PreparedMemory,
) -> Effect[NoneType, CompensatedFailure[Original, E, R.Engine.Error, B], R]:
    return _on_failure[Original, A, E, B, R, Body, on_run_memory, on_memory](
        definition^, original^, identity^, body^, construction
    )
