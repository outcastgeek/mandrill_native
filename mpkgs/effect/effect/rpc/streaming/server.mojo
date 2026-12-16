"""Acknowledged streaming sessions over canonical scoped Effect iteration."""
from std.atomic import Atomic
from std.builtin.rebind import rebind_var
from std.utils import Variant
from .types import RpcStreamSession, RpcStreamEnvironment, RpcStreamOperation
from .handler import RpcStreamHandler, RpcStreamContext
from .producer import RpcStreamProducer, RpcProduced
from ..wire import (
    RpcEnvelope,
    RpcEnvelopeKind,
    RpcEnvelopePolicy,
    RpcMetadata,
    RpcWireError,
    _policy,
    decode_envelope,
)
from ..definition import RpcCallId
from ...core.computation import Effect, EffectConstruction, Exit, HasMemory
from ...core.outcome import Outcome, FailureReason, PrimaryOutcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.iteration import iterate_with_storage
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...schema.json import JsonValue, ValueKind
from ...schema.issue import SchemaIssue
from ...schema.validation import check_json_limits
from ...encoding.owned import EncodingBytes
from ...encoding.frame import complete_frames
from ...encoding.frame_parts import FrameParts
from ...scope.execution import PreparedScopedExecution
from ...scope.owner import ResourceValue
from ...scope.resource import (
    ResourceBinding,
    _OwnedEffectAcquire,
    _ReleaseEnvironment,
)


@fieldwise_init
struct _Value[T: Movable & Deinitable, tag: Int](Movable):
    var value: Self.T

    def take(deinit self) -> Self.T:
        return self.value^


@fieldwise_init
struct _Mark[tag: Int](ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Sequence(ImplicitlyCopyable):
    var expected: UInt64
    var actual: UInt64


struct RpcStreamServerError[E: Movable & Deinitable, B: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[
        MemoryError,
        _Value[Self.E, 1],
        _Value[SchemaIssue, 2],
        _Value[SchemaIssue, 3],
        _Value[SchemaIssue, 4],
        _Value[SchemaIssue, 5],
        RpcWireError,
        _Value[Self.B, 6],
        _Mark[7],
        _Mark[8],
        _Value[RpcEnvelopeKind, 9],
        _Value[RpcEnvelopeKind, 10],
        _Mark[11],
        _Mark[12],
        _Mark[13],
        _Sequence,
        _Mark[14],
        _Mark[15],
        _Mark[16],
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.B]()
        require_owned_capture[SchemaIssue]()

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    @staticmethod
    def handler(var value: Self.E) -> Self:
        return Self(_Value[Self.E, 1](value^))

    @staticmethod
    def request_schema(var value: SchemaIssue) -> Self:
        return Self(_Value[SchemaIssue, 2](value^))

    @staticmethod
    def chunk_schema(var value: SchemaIssue) -> Self:
        return Self(_Value[SchemaIssue, 3](value^))

    @staticmethod
    def terminal_schema(var value: SchemaIssue) -> Self:
        return Self(_Value[SchemaIssue, 4](value^))

    @staticmethod
    def error_schema(var value: SchemaIssue) -> Self:
        return Self(_Value[SchemaIssue, 5](value^))

    @staticmethod
    def wire(var value: RpcWireError) -> Self:
        return Self(value^)

    @staticmethod
    def transport(var value: Self.B) -> Self:
        return Self(_Value[Self.B, 6](value^))

    @staticmethod
    def disconnected() -> Self:
        return Self(_Mark[7]())

    @staticmethod
    def operation_mismatch() -> Self:
        return Self(_Mark[8]())

    @staticmethod
    def unexpected_request_kind(var value: RpcEnvelopeKind) -> Self:
        return Self(_Value[RpcEnvelopeKind, 9](value^))

    @staticmethod
    def unexpected_acknowledgement_kind(var value: RpcEnvelopeKind) -> Self:
        return Self(_Value[RpcEnvelopeKind, 10](value^))

    @staticmethod
    def correlation_mismatch() -> Self:
        return Self(_Mark[11]())

    @staticmethod
    def missing_sequence() -> Self:
        return Self(_Mark[12]())

    @staticmethod
    def invalid_control_payload() -> Self:
        return Self(_Mark[13]())

    @staticmethod
    def sequence_mismatch(expected: UInt64, actual: UInt64) -> Self:
        return Self(_Sequence(expected, actual))

    @staticmethod
    def sequence_exhausted() -> Self:
        return Self(_Mark[14]())

    @staticmethod
    def cancelled() -> Self:
        return Self(_Mark[15]())

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Mark[16]())

    def is_handler(self) -> Bool:
        return self._arm.isa[_Value[Self.E, 1]]()

    def is_cancelled(self) -> Bool:
        return self._arm.isa[_Mark[15]]()

    def is_disconnected(self) -> Bool:
        return self._arm.isa[_Mark[7]]()

    def is_sequence_mismatch(self) -> Bool:
        return self._arm.isa[_Sequence]()

    def take_handler(deinit self) -> Self.E:
        return self._arm^.unwrap[_Value[Self.E, 1]]().take()


def _memory[
    E: Movable & Deinitable, B: Movable & Deinitable
](error: MemoryError) -> RpcStreamServerError[E, B]:
    return RpcStreamServerError[E, B].memory(error)


def _transport[
    E: Movable & Deinitable, B: Movable & Deinitable
](capture: NoneType, var error: B) -> RpcStreamServerError[E, B]:
    return RpcStreamServerError[E, B].transport(error^)


def _handler[
    E: Movable & Deinitable, B: Movable & Deinitable
](capture: NoneType, var error: E) -> RpcStreamServerError[E, B]:
    return RpcStreamServerError[E, B].handler(error^)


def _project[
    R: HasMemory & Deinitable
](memory: PreparedMemory, outer: R) raises MemoryError -> RpcStreamEnvironment:
    return RpcStreamEnvironment(memory.try_clone())


struct _First(Movable, UnsafeAuditedCapture):
    var claimed: Atomic[Int64]
    var bytes: Optional[EncodingBytes]

    def __init__(out self, var bytes: EncodingBytes):
        self.claimed = Atomic(Int64(0))
        self.bytes = bytes^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[EncodingBytes]()


@fieldwise_init
struct _Close[E: Movable & Deinitable, B: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var environment: SharedSlot[
        _ReleaseEnvironment[PreparedMemory, RpcStreamEnvironment]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def _release[
    E: Movable & Deinitable, S: RpcStreamSession
](
    capture: _Close[E, S.Error],
    var session: SharedSlot[S],
    primary: PrimaryOutcome[RpcStreamServerError[E, S.Error]],
) raises FailureReason[RpcStreamServerError[E, S.Error]] -> _OwnedEffectAcquire[
    PreparedMemory,
    NoneType,
    RpcStreamServerError[E, S.Error],
    RpcStreamEnvironment,
]:
    comptime Error = RpcStreamServerError[E, S.Error]
    try:
        var environment = capture.environment.try_clone()
        var memory = environment.value().capture.value().try_clone()
        var selected = EffectConstruction[Error, RpcStreamEnvironment](
            memory^, _memory[E, S.Error]
        )
        var program = (
            session.value()
            .close()
            .map_error_with_storage[NoneType, Error, _transport[E, S.Error]](
                selected, None
            )
        )
        return _OwnedEffectAcquire[
            PreparedMemory, NoneType, Error, RpcStreamEnvironment
        ](program^, environment^)
    except error:
        raise FailureReason[Error].expected(Error.memory(error))


@fieldwise_init
struct _Input[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    S: RpcStreamSession,
](Movable, UnsafeAuditedCapture):
    var server: RpcStreamServer[Self.Q, Self.C, Self.T, Self.E, Self.R]
    var session: SharedSlot[Self.S]
    var construction: EffectConstruction[
        RpcStreamServerError[Self.E, Self.S.Error], Self.R
    ]
    var first: Optional[SharedSlot[_First]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            RpcStreamHandler[Self.Q, Self.C, Self.T, Self.E, Self.R]
        ]()
        require_owned_capture[Self.S]()


struct _State[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    S: RpcStreamSession,
](Movable, UnsafeAuditedCapture):
    comptime Producer = RpcStreamProducer[Self.C, Self.T, Self.E, Self.R]
    var input: _Input[Self.Q, Self.C, Self.T, Self.E, Self.R, Self.S]
    var producer: Optional[Self.Producer]
    var call: Optional[RpcCallId]
    var sequence: Optional[UInt64]
    var phase: Int

    def __init__(
        out self,
        var input: _Input[Self.Q, Self.C, Self.T, Self.E, Self.R, Self.S],
    ):
        self.input = input^
        self.producer = None
        self.call = None
        self.sequence = UInt64(1)
        self.phase = 0

    @staticmethod
    @inline(.always)
    def audit_capture():
        _Input[Self.Q, Self.C, Self.T, Self.E, Self.R, Self.S].audit_capture()


struct _Machine[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    S: RpcStreamSession,
]:
    comptime Error = RpcStreamServerError[Self.E, Self.S.Error]
    comptime State = _State[Self.Q, Self.C, Self.T, Self.E, Self.R, Self.S]
    comptime Input = _Input[Self.Q, Self.C, Self.T, Self.E, Self.R, Self.S]
    comptime Owner = SharedSlot[Self.State]
    comptime Producer = RpcStreamProducer[Self.C, Self.T, Self.E, Self.R]

    @staticmethod
    def _result(
        state: Self.Owner, var outcome: Outcome[Self.Owner, Self.Error]
    ) -> Effect[Self.Owner, Self.Error, Self.R]:
        return Effect[
            Self.Owner, Self.Error, Self.R
        ].from_result_once_with_storage(
            state.value().input.construction, outcome^
        )

    @staticmethod
    def _failure(
        state: Self.Owner, var error: Self.Error
    ) -> Effect[Self.Owner, Self.Error, Self.R]:
        return Self._result(
            state, Outcome[Self.Owner, Self.Error].failure(error^)
        )

    @staticmethod
    def _native[
        V: Movable & Deinitable
    ](
        state: Self.Owner,
        var native: Effect[V, Self.S.Error, RpcStreamEnvironment],
    ) -> Effect[V, Self.Error, Self.R]:
        ref construction = state.value().input.construction
        try:
            var selected = EffectConstruction[
                Self.Error, RpcStreamEnvironment
            ].from_pool(
                construction.memory().try_clone(), construction._on_memory
            )
            var mapped = native^.map_error_with_storage[
                NoneType, Self.Error, _transport[Self.E, Self.S.Error]
            ](selected, None)
            return mapped^.provide_some_with_storage[
                PreparedMemory, Self.R, _project[Self.R]
            ](construction, construction.memory().try_clone())
        except error:
            return .construction_refused(construction, error^)

    @staticmethod
    def _decode(
        state: Self.Owner, bytes: EncodingBytes
    ) raises Self.Error -> RpcEnvelope:
        ref data = state.value().input
        var frames: type_of(
            complete_frames(bytes.as_slice(), data.server.policy.frame)
        )
        try:
            frames = complete_frames(bytes.as_slice(), data.server.policy.frame)
        except error:
            raise Self.Error.wire(RpcWireError.frame(error^))
        if frames.count != 1:
            raise Self.Error.wire(RpcWireError.invalid_envelope())
        try:
            return decode_envelope(
                frames.payload, data.server.policy, data.construction.memory()
            )
        except error:
            raise Self.Error.wire(error^)

    @staticmethod
    def _request(
        state: Self.Owner, var bytes: Optional[EncodingBytes], mut env: Self.R
    ) -> Effect[Self.Owner, Self.Error, Self.R]:
        if not bytes:
            return Self._failure(state, Self.Error.disconnected())
        var envelope: RpcEnvelope
        try:
            envelope = Self._decode(state, bytes.value())
        except error:
            return Self._failure(state, error^)
        var operation, version, call, kind, _, payload, metadata = (
            envelope^.into_parts()
        )
        ref definition = state.value().input.server.handler.operation()
        if (
            operation != definition.spec().id
            or version != definition.spec().version
        ):
            return Self._failure(state, Self.Error.operation_mismatch())
        if not kind.is_request():
            return Self._failure(
                state, Self.Error.unexpected_request_kind(kind^)
            )
        var request: Self.Q
        try:
            check_json_limits(payload, _policy(definition.limits()))
            request = definition.request_codec().decode_ref(payload)
        except issue:
            return Self._failure(state, Self.Error.request_schema(issue^))
        try:
            state._unsafe_mut_pointer()[].call = call.try_clone()
            var context = RpcStreamContext(call^, metadata^)
            var opening = (
                state.value()
                .input.server.handler.call(request^, context^)
                .map_error_with_storage[
                    NoneType, Self.Error, _handler[Self.E, Self.S.Error]
                ](state.value().input.construction, None)
            )
            var result = opening^.either_with_storage(
                state.value().input.construction
            )
            return result^.flat_map_with_storage[
                Self.Owner, Self.Owner, Self._opened
            ](state.value().input.construction, state.try_clone())
        except error:
            return .construction_refused(
                state.value().input.construction, error^
            )

    @staticmethod
    def _opened(
        state: Self.Owner,
        var result: Outcome[Self.Producer, Self.Error],
        mut env: Self.R,
    ) -> Effect[Self.Owner, Self.Error, Self.R]:
        try:
            state._unsafe_mut_pointer()[].producer = result^.take()
        except error:
            return Self._domain(state, error^)
        state._unsafe_mut_pointer()[].phase = 1
        try:
            return Self._result(
                state,
                Outcome[Self.Owner, Self.Error].success(state.try_clone()),
            )
        except error:
            return .construction_refused(
                state.value().input.construction, error^
            )

    @staticmethod
    def _send(
        state: Self.Owner,
        var payload: JsonValue,
        var kind: RpcEnvelopeKind,
        sequence: Optional[UInt64],
        next_phase: Int,
    ) -> Effect[Self.Owner, Self.Error, Self.R]:
        ref data = state.value().input
        ref operation = data.server.handler.operation()
        try:
            var frame: FrameParts
            var envelope = RpcEnvelope(
                operation.spec().id.try_clone(),
                operation.spec().version,
                state.value().call.value().try_clone(),
                kind^,
                sequence,
                payload^,
                RpcMetadata.empty(data.construction.memory()),
            )
            try:
                frame = envelope.encode(
                    data.server.policy, data.construction.memory()
                )
            except wire:
                return Self._failure(state, Self.Error.wire(wire^))
            var sent = Self._native[NoneType](
                state, data.session.value().send(frame^)
            )
            return sent^.flat_map_with_storage[
                Tuple[Self.Owner, Int], Self.Owner, Self._sent
            ](data.construction, (state.try_clone(), next_phase))
        except memory:
            return .construction_refused(data.construction, memory^)

    @staticmethod
    def _sent(
        capture: Tuple[Self.Owner, Int], var unit: NoneType, mut env: Self.R
    ) -> Effect[Self.Owner, Self.Error, Self.R]:
        ref state = capture[0]
        state._unsafe_mut_pointer()[].phase = capture[1]
        try:
            return Self._result(
                state,
                Outcome[Self.Owner, Self.Error].success(state.try_clone()),
            )
        except memory:
            return .construction_refused(
                state.value().input.construction, memory^
            )

    @staticmethod
    def _domain(
        state: Self.Owner, var error: Self.Error
    ) -> Effect[Self.Owner, Self.Error, Self.R]:
        if not error.is_handler():
            return Self._failure(state, error^)
        var domain = error^.take_handler()
        var payload: JsonValue
        try:
            payload = (
                state.value()
                .input.server.handler.operation()
                .error_codec()
                .encode_ref(domain)
            )
            check_json_limits(
                payload,
                _policy(
                    state.value().input.server.handler.operation().limits()
                ),
            )
        except issue:
            return Self._failure(state, Self.Error.error_schema(issue^))
        return Self._send(
            state, payload^, RpcEnvelopeKind.domain_error(), None, 3
        )

    @staticmethod
    def _produced(
        state: Self.Owner,
        var result: Outcome[RpcProduced[Self.C, Self.T], Self.Error],
        mut env: Self.R,
    ) -> Effect[Self.Owner, Self.Error, Self.R]:
        var produced: RpcProduced[Self.C, Self.T]
        try:
            produced = result^.take()
        except error:
            return Self._domain(state, error^)
        var payload: JsonValue
        if produced.is_terminal():
            var terminal = produced^.take_terminal()
            var value = terminal.take()
            try:
                payload = (
                    state.value()
                    .input.server.handler.operation()
                    .terminal_codec()
                    .encode_ref(value)
                )
                check_json_limits(
                    payload,
                    _policy(
                        state.value().input.server.handler.operation().limits()
                    ),
                )
            except issue:
                return Self._failure(state, Self.Error.terminal_schema(issue^))
            return Self._send(
                state, payload^, RpcEnvelopeKind.stream_end(), None, 3
            )
        if not state.value().sequence:
            return Self._failure(state, Self.Error.sequence_exhausted())
        var chunk = produced^.take_chunk()
        var value = chunk.take()
        try:
            payload = (
                state.value()
                .input.server.handler.operation()
                .chunk_codec()
                .encode_ref(value)
            )
            check_json_limits(
                payload,
                _policy(
                    state.value().input.server.handler.operation().limits()
                ),
            )
        except issue:
            return Self._failure(state, Self.Error.chunk_schema(issue^))
        return Self._send(
            state,
            payload^,
            RpcEnvelopeKind.stream_chunk(),
            state.value().sequence,
            2,
        )

    @staticmethod
    def _ack(
        state: Self.Owner, var bytes: Optional[EncodingBytes], mut env: Self.R
    ) -> Effect[Self.Owner, Self.Error, Self.R]:
        if not bytes:
            return Self._failure(state, Self.Error.disconnected())
        var envelope: RpcEnvelope
        try:
            envelope = Self._decode(state, bytes.value())
        except error:
            return Self._failure(state, error^)
        ref operation = state.value().input.server.handler.operation()
        if (
            envelope.operation != operation.spec().id
            or envelope.version != operation.spec().version
        ):
            return Self._failure(state, Self.Error.operation_mismatch())
        if envelope.call != state.value().call.value():
            return Self._failure(state, Self.Error.correlation_mismatch())
        var null_payload: Bool
        try:
            null_payload = envelope.payload.kind() == ValueKind.null
        except issue:
            return Self._failure(
                state, Self.Error.wire(RpcWireError.json(issue^))
            )
        if envelope.kind == RpcEnvelopeKind.cancel():
            if not null_payload:
                return Self._failure(
                    state, Self.Error.invalid_control_payload()
                )
            return Self._failure(state, Self.Error.cancelled())
        if envelope.kind != RpcEnvelopeKind.acknowledge():
            return Self._failure(
                state,
                Self.Error.unexpected_acknowledgement_kind(
                    envelope.kind.copy()
                ),
            )
        if not null_payload:
            return Self._failure(state, Self.Error.invalid_control_payload())
        if not envelope.sequence:
            return Self._failure(state, Self.Error.missing_sequence())
        var expected = state.value().sequence.value()
        var actual = envelope.sequence.value()
        if actual != expected:
            return Self._failure(
                state, Self.Error.sequence_mismatch(expected, actual)
            )
        if expected == UInt64.max:
            state._unsafe_mut_pointer()[].sequence = None
        else:
            state._unsafe_mut_pointer()[].sequence = expected + 1
        state._unsafe_mut_pointer()[].phase = 1
        try:
            return Self._result(
                state,
                Outcome[Self.Owner, Self.Error].success(state.try_clone()),
            )
        except error:
            return .construction_refused(
                state.value().input.construction, error^
            )

    @staticmethod
    def _continue(state: Self.Owner, env: Self.R) -> Bool:
        return state.value().phase != 3

    @staticmethod
    def _step(
        var state: Self.Owner, mut env: Self.R
    ) -> Effect[Self.Owner, Self.Error, Self.R]:
        ref data = state.value().input
        try:
            if state.value().phase == 0:
                if data.first:
                    var first = data.first.value()._unsafe_mut_pointer()
                    var expected = Int64(0)
                    if (
                        not first[].claimed.compare_exchange(expected, 1)
                        or not first[].bytes
                    ):
                        return Self._failure(state, Self.Error.input_consumed())
                    var value = Effect[
                        Optional[EncodingBytes], Self.Error, Self.R
                    ].from_result_once_with_storage(
                        data.construction,
                        Outcome[Optional[EncodingBytes], Self.Error].success(
                            first[].bytes.take()
                        ),
                    )
                    return value^.flat_map_with_storage[
                        Self.Owner, Self.Owner, Self._request
                    ](data.construction, state.try_clone())
                var receive = Self._native[Optional[EncodingBytes]](
                    state, data.session.value().receive_frame()
                )
                return receive^.flat_map_with_storage[
                    Self.Owner, Self.Owner, Self._request
                ](data.construction, state.try_clone())
            if state.value().phase == 1:
                var pull = (
                    state.value()
                    .producer.value()
                    .pull()
                    .map_error_with_storage[
                        NoneType, Self.Error, _handler[Self.E, Self.S.Error]
                    ](data.construction, None)
                )
                var result = pull^.either_with_storage(data.construction)
                return result^.flat_map_with_storage[
                    Self.Owner, Self.Owner, Self._produced
                ](data.construction, state.try_clone())
            var receive = Self._native[Optional[EncodingBytes]](
                state, data.session.value().receive_frame()
            )
            return receive^.flat_map_with_storage[
                Self.Owner, Self.Owner, Self._ack
            ](data.construction, state.try_clone())
        except error:
            return .construction_refused(data.construction, error^)

    @staticmethod
    def _unit(capture: NoneType, var state: Self.Owner) -> NoneType:
        return None

    @staticmethod
    def _use(
        input: Self.Input,
        var resource: ResourceValue[SharedSlot[Self.S]],
        mut env: Self.R,
    ) -> Effect[NoneType, Self.Error, Self.R]:
        try:
            var fresh = Self.Input(
                input.server.try_clone(),
                input.session.try_clone(),
                input.construction.try_clone(),
                None,
            )
            if input.first:
                fresh.first = input.first.value().try_clone()
            var state = (
                input.construction.memory()
                .reserve[Self.State]()
                .initialize(Self.State(fresh^))
                .share()
            )
            var initial = Effect[
                Self.Owner, Self.Error, Self.R
            ].from_result_once_with_storage(
                input.construction,
                Outcome[Self.Owner, Self.Error].success(state^),
            )
            var loop = iterate_with_storage[
                Self.Owner, Self.Error, Self.R, Self._continue, Self._step
            ](input.construction, initial^)
            return loop^.map_with_storage[NoneType, NoneType, Self._unit](
                input.construction, None
            )
        except error:
            return .construction_refused(input.construction, error^)

    @staticmethod
    def _acquire(
        session: SharedSlot[Self.S], mut env: Self.R
    ) -> Exit[SharedSlot[Self.S], Self.Error]:
        try:
            return .success(session.try_clone())
        except error:
            return .failure(
                FailureReason[Self.Error].expected(Self.Error.memory(error))
            )

    @staticmethod
    def serve(
        server: RpcStreamServer[Self.Q, Self.C, Self.T, Self.E, Self.R],
        construction: EffectConstruction[Self.Error, Self.R],
        execution: PreparedScopedExecution[Self.Error],
        session: SharedSlot[Self.S],
        var first: Optional[EncodingBytes],
    ) -> Effect[NoneType, Self.Error, Self.R]:
        comptime Release = _OwnedEffectAcquire[
            PreparedMemory, NoneType, Self.Error, RpcStreamEnvironment
        ]
        try:
            var memory = construction.memory().try_clone()
            var release_memory = (
                memory.reserve[PreparedMemory]()
                .initialize(memory.try_clone())
                .share()
            )
            var release_env = (
                memory.reserve[
                    _ReleaseEnvironment[PreparedMemory, RpcStreamEnvironment]
                ]()
                .initialize(
                    _ReleaseEnvironment[PreparedMemory, RpcStreamEnvironment](
                        release_memory^,
                        RpcStreamEnvironment(memory.try_clone()),
                    )
                )
                .share()
            )
            var close = _Close[Self.E, Self.S.Error](release_env^)
            var input = Self.Input(
                server.try_clone(),
                session.try_clone(),
                construction.try_clone(),
                None,
            )
            if first:
                input.first = (
                    memory.reserve[_First]()
                    .initialize(_First(first.take()))
                    .share()
                )
            var acquire = Effect[
                SharedSlot[Self.S], Self.Error, Self.R
            ].leaf_reason_with_storage[SharedSlot[Self.S], Self._acquire](
                construction, session.try_clone()
            )
            var binding = ResourceBinding[
                _Close[Self.E, Self.S.Error],
                SharedSlot[Self.S],
                Self.Error,
                Self.R,
                Release,
                _release[Self.E, Self.S],
            ].new(acquire^, close^, memory)
            return binding.use_with_storage[Self.Input, NoneType, Self._use](
                construction, input^, execution
            )
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct RpcStreamServer[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var handler: RpcStreamHandler[Self.Q, Self.C, Self.T, Self.E, Self.R]
    var policy: RpcEnvelopePolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            RpcStreamHandler[Self.Q, Self.C, Self.T, Self.E, Self.R]
        ]()

    @staticmethod
    def new(
        var handler: RpcStreamHandler[Self.Q, Self.C, Self.T, Self.E, Self.R],
        policy: RpcEnvelopePolicy,
    ) -> Self:
        return Self(handler^, policy.copy())

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.handler.try_clone(), self.policy.copy())

    def serve[
        S: RpcStreamSession
    ](
        self,
        construction: EffectConstruction[
            RpcStreamServerError[Self.E, S.Error], Self.R
        ],
        execution: PreparedScopedExecution[
            RpcStreamServerError[Self.E, S.Error]
        ],
        accepted: SharedSlot[S],
    ) -> Effect[NoneType, RpcStreamServerError[Self.E, S.Error], Self.R]:
        return _Machine[Self.Q, Self.C, Self.T, Self.E, Self.R, S].serve(
            self, construction, execution, accepted, None
        )

    def serve_prefetched[
        S: RpcStreamSession
    ](
        self,
        construction: EffectConstruction[
            RpcStreamServerError[Self.E, S.Error], Self.R
        ],
        execution: PreparedScopedExecution[
            RpcStreamServerError[Self.E, S.Error]
        ],
        accepted: SharedSlot[S],
        var first: EncodingBytes,
    ) -> Effect[NoneType, RpcStreamServerError[Self.E, S.Error], Self.R]:
        return _Machine[Self.Q, Self.C, Self.T, Self.E, Self.R, S].serve(
            self, construction, execution, accepted, first^
        )
