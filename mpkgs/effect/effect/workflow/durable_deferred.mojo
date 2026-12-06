"""Typed durable signal tokens over acknowledged engine records."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.builtin.rebind import rebind_var
from .identity import WorkflowRunId, WorkflowSignalId, WorkflowVersion
from .types import HasWorkflowEngine, StoredRecordedSignal as RawSignal
from .signals import RecordedSignal
from .typed import _raw_run
from .codec import WorkflowCodecError, encode_json, decode_json
from ..core.identity import _ErasedIdentity
from ..core.encoded import EncodedBytes
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import Outcome
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..schema.codec_parts.boxed import BoxedPureCodec
from ..schema.codec import RawPureCodec
from ..schema.ast import HasSchemaAst
from ..schema.json import JsonValue
from ..schema.context import ParseLimits, ParseContext
from ..schema.issue import SchemaIssue


@fieldwise_init
struct _Engine[X: Movable & Deinitable](Movable):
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


struct DurableSignalError[X: Movable & Deinitable](Movable):
    comptime Engine = 1
    comptime Codec = 2
    comptime RecordedSignalMismatch = 3
    comptime InputConsumed = 4
    var _arm: Variant[_Engine[Self.X], _Codec, _Mismatch, _Consumed]

    def __init__(
        out self,
        var arm: Variant[_Engine[Self.X], _Codec, _Mismatch, _Consumed],
    ):
        self._arm = arm^

    @staticmethod
    def engine(var error: Self.X) -> Self:
        return Self(_Engine[Self.X](error^))

    @staticmethod
    def codec(var error: WorkflowCodecError) -> Self:
        return Self(_Codec(error^))

    @staticmethod
    def recorded_signal_mismatch() -> Self:
        return Self(_Mismatch())

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Consumed())

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self.codec(WorkflowCodecError.schema(SchemaIssue.backing(error)))

    def kind(self) -> Int:
        if self._arm.isa[_Engine[Self.X]]():
            return Self.Engine
        if self._arm.isa[_Codec]():
            return Self.Codec
        if self._arm.isa[_Mismatch]():
            return Self.RecordedSignalMismatch
        return Self.InputConsumed

    def engine_error(ref self) -> ref[self._arm[_Engine[Self.X]].error] Self.X:
        return self._arm[_Engine[Self.X]].error

    def codec_error(
        ref self,
    ) -> ref[self._arm[_Codec].error] WorkflowCodecError:
        return self._arm[_Codec].error


@fieldwise_init
struct _Ready[A: Movable & Deinitable](Movable):
    var value: Self.A

    def into_value(deinit self) -> Self.A:
        return self.value^


@fieldwise_init
struct _Waiting(Movable):
    pass


struct DurableSignalWait[A: Movable & Deinitable](Movable):
    var _arm: Variant[_Ready[Self.A], _Waiting]

    def __init__(out self, var arm: Variant[_Ready[Self.A], _Waiting]):
        self._arm = arm^

    @staticmethod
    def ready(var value: Self.A) -> Self:
        return Self(_Ready[Self.A](value^))

    @staticmethod
    def waiting() -> Self:
        return Self(_Waiting())

    def is_ready(self) -> Bool:
        return self._arm.isa[_Ready[Self.A]]()

    def into_ready(deinit self) -> Optional[Self.A]:
        if self._arm.isa[_Ready[Self.A]]():
            var arm = self._arm^
            var ready = arm^.unwrap[_Ready[Self.A]]()
            return Optional[Self.A](value=ready^.into_value())
        return None


@fieldwise_init
struct DurableDeferred[A: Movable & Deinitable](Movable):
    var run: WorkflowRunId
    var signal: WorkflowSignalId
    var version: WorkflowVersion
    var codec: BoxedPureCodec[Self.A, JsonValue]
    var limits: ParseLimits
    var controls: PreparedMemory

    @staticmethod
    def from_codec[
        C: RawPureCodec & HasSchemaAst
    ](
        var run: WorkflowRunId,
        var signal: WorkflowSignalId,
        version: WorkflowVersion,
        var codec: C,
        limits: ParseLimits,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        comptime assert (
            C.A == Self.A and C.Encoded == JsonValue
        ), "durable signal codec must preserve its application and JSON roles"
        return Self(
            run^,
            signal^,
            version,
            BoxedPureCodec[Self.A, JsonValue].from_codec(codec^, controls),
            limits,
            controls.try_clone(),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.run.try_clone(),
            self.signal.try_clone(),
            self.version,
            self.codec.try_clone(),
            self.limits,
            self.controls.try_clone(),
        )

    def encode(
        self, value: Self.A
    ) raises WorkflowCodecError -> RecordedSignal[EncodedBytes]:
        var context: Optional[ParseContext] = None
        var json: JsonValue
        try:
            json = self.codec.encode_in_ref(value, context)
        except issue:
            raise WorkflowCodecError.schema(issue^)
        var identity: WorkflowSignalId
        try:
            identity = self.signal.try_clone()
        except error:
            raise WorkflowCodecError.schema(SchemaIssue.backing(error))
        return RecordedSignal(
            identity^,
            self.version,
            encode_json(json, self.limits, self.controls),
        )

    def decode(
        self, signal: RecordedSignal[EncodedBytes]
    ) raises WorkflowCodecError -> Self.A:
        if not signal.identity.equals(self.signal):
            raise WorkflowCodecError.identity_mismatch()
        if signal.version.value() != self.version.value():
            raise WorkflowCodecError.version_mismatch()
        var json = decode_json(
            signal.payload.as_span(), self.limits, self.controls
        )
        var context: Optional[ParseContext] = None
        try:
            return self.codec.decode_in_ref(json, context)
        except issue:
            raise WorkflowCodecError.schema(issue^)

    def complete[
        R: HasMemory & HasWorkflowEngine
    ](
        self,
        var value: Self.A,
        construction: EffectConstruction[DurableSignalError[R.Engine.Error], R],
    ) -> Effect[
        RecordedSignal[EncodedBytes], DurableSignalError[R.Engine.Error], R
    ]:
        _check[R]()
        try:
            var input = (
                construction.memory()
                .reserve[_Input[Self.A]]()
                .initialize(_Input[Self.A](value^))
                .share()
            )
            var capture = _Complete[Self.A](self.try_clone(), input^)
            return Effect[
                RecordedSignal[EncodedBytes],
                DurableSignalError[R.Engine.Error],
                R,
            ]._leaf_with_storage[_Complete[Self.A], _complete[Self.A, R]](
                construction, capture^
            )
        except error:
            return .construction_refused(construction, error^)

    def wait[
        R: HasMemory & HasWorkflowEngine
    ](
        self,
        construction: EffectConstruction[DurableSignalError[R.Engine.Error], R],
    ) -> Effect[
        DurableSignalWait[Self.A], DurableSignalError[R.Engine.Error], R
    ]:
        _check[R]()
        try:
            return Effect[
                DurableSignalWait[Self.A], DurableSignalError[R.Engine.Error], R
            ]._leaf_with_storage[Self, _wait[Self.A, R]](
                construction, self.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)

    def inspect[
        R: HasMemory & HasWorkflowEngine
    ](
        self,
        construction: EffectConstruction[DurableSignalError[R.Engine.Error], R],
    ) -> Effect[Optional[Self.A], DurableSignalError[R.Engine.Error], R]:
        _check[R]()
        try:
            return Effect[
                Optional[Self.A], DurableSignalError[R.Engine.Error], R
            ]._leaf_with_storage[Self, _inspect[Self.A, R]](
                construction, self.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)


def _check[R: HasMemory & HasWorkflowEngine]():
    comptime assert (
        R.Engine.Key == _ErasedIdentity
    ), "durable signal operations require the checked typed identity adapter"
    comptime assert (
        R.Engine.Bytes == EncodedBytes
    ), "durable JSON signals use the canonical immutable encoded byte owner"


struct _Input[A: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var value: Optional[Self.A]

    def __init__(out self, var value: Self.A):
        self.gate = BlockingSpinLock()
        self.value = Optional[Self.A](value=value^)


@fieldwise_init
struct _Complete[A: Movable & Deinitable](Movable):
    var token: DurableDeferred[Self.A]
    var input: SharedSlot[_Input[Self.A]]


def _complete[
    A: Movable & Deinitable, R: HasMemory & HasWorkflowEngine
](capture: _Complete[A], mut env: R) -> Outcome[
    RecordedSignal[EncodedBytes], DurableSignalError[R.Engine.Error]
]:
    comptime E = DurableSignalError[R.Engine.Error]
    var pointer = capture.input._unsafe_mut_pointer()
    var value: Optional[A] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].value:
            value = pointer[].value.take()
    if not value:
        return .failure(E.input_consumed())
    var expected: RecordedSignal[EncodedBytes]
    try:
        expected = capture.token.encode(value.value())
    except error:
        return .failure(E.codec(error^))
    var run: WorkflowRunId
    var encoded: RecordedSignal[EncodedBytes]
    try:
        run = capture.token.run.try_clone()
        encoded = expected.try_clone()
    except error:
        return .failure(E.memory(error))
    var raw = encoded^._erase()
    var compared: RecordedSignal[EncodedBytes]
    try:
        compared = expected.try_clone()
    except error:
        return .failure(E.memory(error))
    var expected_raw = compared^._erase()
    var recorded: RawSignal[R.Engine.Key, R.Engine.Bytes]
    try:
        recorded = env.workflow_engine().deliver_signal_now(
            _raw_run[R](run^),
            rebind_var[RawSignal[R.Engine.Key, R.Engine.Bytes]](raw^),
        )
    except error:
        return .failure(E.engine(error^))
    var normalized = rebind_var[RawSignal[_ErasedIdentity, EncodedBytes]](
        recorded^
    )
    if (
        not normalized.identity.equals(expected_raw.identity)
        or normalized.version != expected_raw.version
        or not normalized.payload.equals(expected_raw.payload)
    ):
        return .failure(E.recorded_signal_mismatch())
    try:
        return .success(RecordedSignal[EncodedBytes]._from_raw(normalized^))
    except error:
        return .failure(E.recorded_signal_mismatch())


def _inspect[
    A: Movable & Deinitable, R: HasMemory & HasWorkflowEngine
](token: DurableDeferred[A], mut env: R) -> Outcome[
    Optional[A], DurableSignalError[R.Engine.Error]
]:
    return _lookup[A, R, False](token, env)


def _lookup[
    A: Movable & Deinitable, R: HasMemory & HasWorkflowEngine, waiting: Bool
](token: DurableDeferred[A], mut env: R) -> Outcome[
    Optional[A], DurableSignalError[R.Engine.Error]
]:
    comptime E = DurableSignalError[R.Engine.Error]
    var run: WorkflowRunId
    var identity: WorkflowSignalId
    try:
        run, identity = token.run.try_clone(), token.signal.try_clone()
    except error:
        return .failure(E.memory(error))
    var raw_id = _ErasedIdentity.from_stable[WorkflowSignalId.RoleType, 4](
        identity^
    )
    var recorded: Optional[RawSignal[R.Engine.Key, R.Engine.Bytes]]
    try:
        comptime if waiting:
            recorded = env.workflow_engine().wait_signal_now(
                _raw_run[R](run^),
                rebind_var[R.Engine.Key](raw_id^),
                Int(token.version.value()),
            )
        else:
            recorded = env.workflow_engine().inspect_signal_now(
                _raw_run[R](run^),
                rebind_var[R.Engine.Key](raw_id^),
                Int(token.version.value()),
            )
    except error:
        return .failure(E.engine(error^))
    if not recorded:
        return .success(None)
    var typed: RecordedSignal[EncodedBytes]
    try:
        typed = RecordedSignal[EncodedBytes]._from_raw(
            rebind_var[RawSignal[_ErasedIdentity, EncodedBytes]](
                recorded.take()
            )
        )
    except error:
        return .failure(E.codec(WorkflowCodecError.identity_mismatch()))
    try:
        return .success(Optional[A](value=token.decode(typed)))
    except error:
        return .failure(E.codec(error^))


def _wait[
    A: Movable & Deinitable, R: HasMemory & HasWorkflowEngine
](token: DurableDeferred[A], mut env: R) -> Outcome[
    DurableSignalWait[A], DurableSignalError[R.Engine.Error]
]:
    var lookup = _lookup[A, R, True](token, env)
    var value: Optional[A]
    try:
        value = lookup^.take()
    except error:
        return .failure(error^)
    if value:
        return .success(DurableSignalWait[A].ready(value.take()))
    return .success(DurableSignalWait[A].waiting())
