"""Typed activity replay and recording compose the existing Effect graph."""
from std.utils import Variant
from std.builtin.rebind import rebind_var
from .activity_definition import WorkflowActivity
from .codec import WorkflowCodecError, immutable_bytes, encode_json
from .durable import Durable
from ..schema.codec import RawPureCodec
from ..schema.ast import HasSchemaAst
from ..schema.codec_parts.boxed import BoxedPureCodec
from ..schema.context import ParseContext
from ..schema.json import JsonValue
from .identity import WorkflowRunId, WorkflowActivityId
from .typed import _raw_run
from .types import (
    HasWorkflowEngine,
    StoredRecordedActivity as RecordedActivity,
    EncodedWorkflowOutcome,
)
from ..core.identity import _ErasedIdentity
from ..core.encoded import EncodedBytes
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import Outcome
from ..memory.storage import MemoryError, SharedSlot, PreparedMemory
from ..schema.issue import SchemaIssue


@fieldwise_init
struct _Engine[X: Movable & Deinitable](Movable):
    var error: Self.X


@fieldwise_init
struct _Body[X: Movable & Deinitable](Movable):
    var error: Self.X


@fieldwise_init
struct _Codec(Movable):
    var error: WorkflowCodecError


@fieldwise_init
struct _Mismatch(Movable):
    pass


@fieldwise_init
struct _Consumed(Movable):
    pass


struct ActivityRunError[EE: Movable & Deinitable, BE: Movable & Deinitable](
    Movable
):
    comptime Engine = 1
    comptime Body = 2
    comptime Codec = 3
    comptime RecordedActivityMismatch = 4
    comptime InputConsumed = 5
    var _arm: Variant[
        _Engine[Self.EE], _Body[Self.BE], _Codec, _Mismatch, _Consumed
    ]

    def __init__(
        out self,
        var arm: Variant[
            _Engine[Self.EE], _Body[Self.BE], _Codec, _Mismatch, _Consumed
        ],
    ):
        self._arm = arm^

    @staticmethod
    def engine(var error: Self.EE) -> Self:
        return Self(_Engine[Self.EE](error^))

    @staticmethod
    def body(var error: Self.BE) -> Self:
        return Self(_Body[Self.BE](error^))

    @staticmethod
    def codec(var error: WorkflowCodecError) -> Self:
        return Self(_Codec(error^))

    @staticmethod
    def recorded_activity_mismatch() -> Self:
        return Self(_Mismatch())

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Consumed())

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self.codec(WorkflowCodecError.schema(SchemaIssue.backing(error)))

    def kind(self) -> Int:
        if self._arm.isa[_Engine[Self.EE]]():
            return Self.Engine
        if self._arm.isa[_Body[Self.BE]]():
            return Self.Body
        if self._arm.isa[_Codec]():
            return Self.Codec
        if self._arm.isa[_Mismatch]():
            return Self.RecordedActivityMismatch
        return Self.InputConsumed

    def engine_error(
        ref self,
    ) -> ref[self._arm[_Engine[Self.EE]].error] Self.EE:
        return self._arm[_Engine[Self.EE]].error

    def body_error(ref self) -> ref[self._arm[_Body[Self.BE]].error] Self.BE:
        return self._arm[_Body[Self.BE]].error

    def codec_error(
        ref self,
    ) -> ref[self._arm[_Codec].error] WorkflowCodecError:
        return self._arm[_Codec].error


struct ActivityAttempt(ImplicitlyCopyable):
    var _value: UInt32

    def __init__(out self, value: UInt32) raises MemoryError:
        if value == 0:
            raise MemoryError(MemoryError.InvalidRange)
        self._value = value

    def value(self) -> UInt32:
        return self._value


@fieldwise_init
struct _Request[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var description: WorkflowActivity[Self.A, Self.E]
    var run: WorkflowRunId
    var attempt: ActivityAttempt
    var input: EncodedBytes

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.description.try_clone(),
            self.run.try_clone(),
            self.attempt,
            self.input.try_clone(),
        )


@fieldwise_init
struct _Run[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def() -> Effect[Outcome[A, E], B, R],
](Movable):
    var request: _Request[Self.A, Self.E]
    var factory: SharedSlot[Self.F]
    var construction: EffectConstruction[
        ActivityRunError[Self.R.Engine.Error, Self.B], Self.R
    ]


def _body_error[
    EE: Movable & Deinitable, BE: Movable & Deinitable
](unused: NoneType, var error: BE) -> ActivityRunError[EE, BE]:
    return .body(error^)


@fieldwise_init
struct _Record[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
](Movable):
    var request: _Request[Self.A, Self.E]
    var construction: EffectConstruction[
        ActivityRunError[Self.R.Engine.Error, Self.B], Self.R
    ]


def _record[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
](
    capture: _Record[A, E, B, R], var outcome: Outcome[A, E], mut env: R
) -> Effect[Outcome[A, E], ActivityRunError[R.Engine.Error, B], R]:
    comptime Error = ActivityRunError[R.Engine.Error, B]
    var encoded: EncodedWorkflowOutcome[EncodedBytes]
    try:
        encoded = capture.request.description.encode(outcome)
    except error:
        return .from_result_once_with_storage(
            capture.construction, .failure(Error.codec(error^))
        )
    var run: WorkflowRunId
    var record: RecordedActivity[_ErasedIdentity, EncodedBytes]
    var expected: RecordedActivity[_ErasedIdentity, EncodedBytes]
    try:
        run = capture.request.run.try_clone()
        var identity = _ErasedIdentity.from_stable[
            WorkflowActivityId.RoleType, 3
        ](capture.request.description.id.try_clone())
        record = RecordedActivity(
            identity^,
            Int(capture.request.attempt.value()),
            capture.request.input.try_clone(),
            encoded^,
        )
        expected = record.try_clone()
    except error:
        return .construction_refused(capture.construction, error^)
    var stored: RecordedActivity[R.Engine.Key, R.Engine.Bytes]
    try:
        stored = env.workflow_engine().record_activity_now(
            _raw_run[R](run^),
            rebind_var[RecordedActivity[R.Engine.Key, R.Engine.Bytes]](record^),
        )
    except error:
        return .from_result_once_with_storage(
            capture.construction, .failure(Error.engine(error^))
        )
    var acknowledged = rebind_var[
        RecordedActivity[_ErasedIdentity, EncodedBytes]
    ](stored^)
    if (
        not acknowledged.identity.equals(expected.identity)
        or acknowledged.attempt != expected.attempt
        or not acknowledged.encoded_input.equals(expected.encoded_input)
        or not acknowledged.outcome.equals(expected.outcome)
    ):
        return .from_result_once_with_storage(
            capture.construction, .failure(Error.recorded_activity_mismatch())
        )
    return .from_result_once_with_storage(
        capture.construction, .success(outcome^)
    )


def _begin[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def() -> Effect[Outcome[A, E], B, R],
](capture: _Run[A, E, B, R, F], mut env: R) -> Effect[
    Outcome[A, E], ActivityRunError[R.Engine.Error, B], R
]:
    comptime Error = ActivityRunError[R.Engine.Error, B]
    var run: WorkflowRunId
    var identity: WorkflowActivityId
    try:
        run, identity = (
            capture.request.run.try_clone(),
            capture.request.description.id.try_clone(),
        )
    except error:
        return .construction_refused(capture.construction, error^)
    var raw_id = _ErasedIdentity.from_stable[WorkflowActivityId.RoleType, 3](
        identity^
    )
    var recorded: Optional[RecordedActivity[R.Engine.Key, R.Engine.Bytes]]
    try:
        recorded = env.workflow_engine().inspect_activity_now(
            _raw_run[R](run^),
            rebind_var[R.Engine.Key](raw_id^),
            Int(capture.request.attempt.value()),
        )
    except error:
        return .from_result_once_with_storage(
            capture.construction, .failure(Error.engine(error^))
        )
    if recorded:
        var prior = rebind_var[RecordedActivity[_ErasedIdentity, EncodedBytes]](
            recorded.take()
        )
        if not prior.encoded_input.equals(capture.request.input):
            return .from_result_once_with_storage(
                capture.construction,
                .failure(Error.recorded_activity_mismatch()),
            )
        var decoded: Outcome[A, E]
        try:
            decoded = capture.request.description.decode(prior.outcome)
        except error:
            return .from_result_once_with_storage(
                capture.construction, .failure(Error.codec(error^))
            )
        return .from_result_once_with_storage(
            capture.construction, .success(decoded^)
        )
    try:
        # Retain the complete record description before invoking business code.
        var next = _Record[A, E, B, R](
            capture.request.try_clone(), capture.construction.try_clone()
        )
        var program = capture.factory.value()()
        var mapped = program^.map_error_with_storage[
            NoneType, Error, _body_error[R.Engine.Error, B]
        ](capture.construction, None)
        return mapped^.flat_map_with_storage[
            _Record[A, E, B, R], Outcome[A, E], _record[A, E, B, R]
        ](capture.construction, next^)
    except error:
        return .construction_refused(capture.construction, error^)


def run_activity[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def() -> Effect[Outcome[A, E], B, R],
](
    description: WorkflowActivity[A, E],
    var run: WorkflowRunId,
    attempt: ActivityAttempt,
    var body: F,
    construction: EffectConstruction[ActivityRunError[R.Engine.Error, B], R],
) -> Effect[Outcome[A, E], ActivityRunError[R.Engine.Error, B], R]:
    """Replay successes and domain failures before invoking a fresh body.

    Body/runtime failures are not journaled. The external operation may precede
    record refusal; its provider still owns its idempotency contract.
    """
    comptime assert (
        R.Engine.Key == _ErasedIdentity and R.Engine.Bytes == EncodedBytes
    ), "typed activity requires canonical checked identity and byte roles"
    try:
        var empty = immutable_bytes(
            StringSpan("").as_bytes(), construction.memory()
        )
        return _run_bound[A, E, B, R, F](
            description, run^, attempt, empty^, body^, construction
        )
    except error:
        return .construction_refused(construction, error^)


def _run_bound[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def() -> Effect[Outcome[A, E], B, R],
](
    description: WorkflowActivity[A, E],
    var run: WorkflowRunId,
    attempt: ActivityAttempt,
    var input: EncodedBytes,
    var body: F,
    construction: EffectConstruction[ActivityRunError[R.Engine.Error, B], R],
) -> Effect[Outcome[A, E], ActivityRunError[R.Engine.Error, B], R]:
    try:
        var capture = _Run[A, E, B, R, F](
            _Request[A, E](description.try_clone(), run^, attempt, input^),
            construction.capture(body^),
            construction.try_clone(),
        )
        var initial = Effect[
            NoneType, ActivityRunError[R.Engine.Error, B], R
        ].sync_with_storage[NoneType, _unit](construction, None)
        return initial^.flat_map_with_storage[
            _Run[A, E, B, R, F], Outcome[A, E], _start[A, E, B, R, F]
        ](construction, capture^)
    except error:
        return .construction_refused(construction, error^)


def _unit(unused: NoneType) -> NoneType:
    return None


def _start[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def() -> Effect[Outcome[A, E], B, R],
](capture: _Run[A, E, B, R, F], var unused: NoneType, mut env: R) -> Effect[
    Outcome[A, E], ActivityRunError[R.Engine.Error, B], R
]:
    return _begin[A, E, B, R, F](capture, env)


@fieldwise_init
struct _BoundBody[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def(SharedSlot[Q]) -> Effect[Outcome[A, E], B, R],
](Movable, def() -> Effect[Outcome[A, E], B, R]):
    var input: SharedSlot[Self.Q]
    var factory: SharedSlot[Self.F]

    def __call__(self) -> Effect[Outcome[Self.A, Self.E], Self.B, Self.R]:
        return self.factory.value()(self.input)


@fieldwise_init
struct _Call[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def(SharedSlot[Q]) -> Effect[Outcome[A, E], B, R],
](Movable):
    var description: WorkflowActivity[Self.A, Self.E]
    var codec: BoxedPureCodec[Self.Q, JsonValue]
    var input: SharedSlot[Self.Q]
    var factory: SharedSlot[Self.F]
    var run: WorkflowRunId
    var attempt: ActivityAttempt
    var construction: EffectConstruction[
        ActivityRunError[Self.R.Engine.Error, Self.B], Self.R
    ]


def _call[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def(SharedSlot[Q]) -> Effect[Outcome[A, E], B, R],
](capture: _Call[Q, A, E, B, R, F], var unused: NoneType, mut env: R) -> Effect[
    Outcome[A, E], ActivityRunError[R.Engine.Error, B], R
]:
    comptime Error = ActivityRunError[R.Engine.Error, B]
    var context: Optional[ParseContext] = None
    var json: JsonValue
    try:
        json = capture.codec.encode_in_ref(capture.input.value(), context)
    except issue:
        return .from_result_once_with_storage(
            capture.construction,
            .failure(Error.codec(WorkflowCodecError.schema(issue^))),
        )
    var encoded: EncodedBytes
    try:
        encoded = encode_json(
            json, capture.description.limits, capture.construction.memory()
        )
    except error:
        return .from_result_once_with_storage(
            capture.construction, .failure(Error.codec(error^))
        )
    try:
        var body = _BoundBody[Q, A, E, B, R, F](
            capture.input.try_clone(), capture.factory.try_clone()
        )
        return _run_bound[A, E, B, R, _BoundBody[Q, A, E, B, R, F]](
            capture.description,
            capture.run.try_clone(),
            capture.attempt,
            encoded^,
            body^,
            capture.construction,
        )
    except error:
        return .construction_refused(capture.construction, error^)


struct TypedWorkflowActivity[
    Input: Movable & Deinitable,
    Value: Movable & Deinitable,
    DomainError: Movable & Deinitable,
    BodyError: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def(SharedSlot[Input]) -> Effect[
        Outcome[Value, DomainError], BodyError, R
    ],
](Movable):
    comptime Q = Self.Input
    comptime A = Self.Value
    comptime E = Self.DomainError
    comptime B = Self.BodyError
    var _description: WorkflowActivity[Self.A, Self.E]
    var _input: BoxedPureCodec[Self.Q, JsonValue]
    var _body: SharedSlot[Self.F]
    var _controls: PreparedMemory

    @staticmethod
    def new(
        var description: WorkflowActivity[Self.A, Self.E],
        var input: BoxedPureCodec[Self.Q, JsonValue],
        var body: Self.F,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(
            description^,
            input^,
            controls.reserve[Self.F]().initialize(body^).share(),
            controls.try_clone(),
        )

    @staticmethod
    def from_codec[
        C: RawPureCodec & HasSchemaAst
    ](
        var description: WorkflowActivity[Self.A, Self.E],
        var input: C,
        var body: Self.F,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        comptime assert (
            C.A == Self.Q and C.Encoded == JsonValue
        ), "typed activity input codec must preserve Q and JSON"
        return Self.new(
            description^,
            BoxedPureCodec[Self.Q, JsonValue].from_codec(input^, controls),
            body^,
            controls,
        )

    def __init__(
        out self,
        var description: WorkflowActivity[Self.A, Self.E],
        var input: BoxedPureCodec[Self.Q, JsonValue],
        var body: SharedSlot[Self.F],
        var controls: PreparedMemory,
    ):
        self._description = description^
        self._input = input^
        self._body = body^
        self._controls = controls^

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._description.try_clone(),
            self._input.try_clone(),
            self._body.try_clone(),
            self._controls.try_clone(),
        )

    def call(
        self,
        var run: WorkflowRunId,
        attempt: ActivityAttempt,
        var input: Self.Q,
        construction: EffectConstruction[
            ActivityRunError[Self.R.Engine.Error, Self.B], Self.R
        ],
    ) -> Durable[
        Outcome[Self.A, Self.E],
        ActivityRunError[Self.R.Engine.Error, Self.B],
        Self.R,
    ]:
        comptime Result = Effect[
            Outcome[Self.A, Self.E],
            ActivityRunError[Self.R.Engine.Error, Self.B],
            Self.R,
        ]
        comptime DurableResult = Durable[
            Outcome[Self.A, Self.E],
            ActivityRunError[Self.R.Engine.Error, Self.B],
            Self.R,
        ]
        try:
            var shared = (
                construction.memory()
                .reserve[Self.Q]()
                .initialize(input^)
                .share()
            )
            var capture = _Call[Self.Q, Self.A, Self.E, Self.B, Self.R, Self.F](
                self._description.try_clone(),
                self._input.try_clone(),
                shared^,
                self._body.try_clone(),
                run^,
                attempt,
                construction.try_clone(),
            )
            var initial = Effect[
                NoneType, ActivityRunError[Self.R.Engine.Error, Self.B], Self.R
            ].sync_with_storage[NoneType, _unit](construction, None)
            return DurableResult._from_effect(
                initial
                ^.flat_map_with_storage[
                    _Call[Self.Q, Self.A, Self.E, Self.B, Self.R, Self.F],
                    Outcome[Self.A, Self.E],
                    _call[Self.Q, Self.A, Self.E, Self.B, Self.R, Self.F],
                ](construction, capture^)
            )
        except error:
            return DurableResult._from_effect(
                Result.construction_refused(construction, error^)
            )
