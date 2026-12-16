"""Cold stream acquisition; the canonical scope retains the native session."""
from std.atomic import Atomic
from std.builtin.rebind import rebind_var
from ...schema.json import JsonValue
from std.utils.lock import BlockingSpinLock
from .types import (
    RpcStreamOperation,
    RpcStreamSession,
    RpcStreamConnector,
    HasRpcStreamConnector,
    RpcStreamEnvironment,
    RpcStreamError,
    retain_environment,
    RpcStreamItem,
    RpcStreamSequence,
)
from ..definition import RpcCallId, RpcOperationSpec
from ...schema.codec_parts.boxed import BoxedPureCodec
from ...schema.context import ParseLimits
from ..wire import (
    RpcEnvelope,
    RpcEnvelopePolicy,
    RpcEnvelopeKind,
    RpcMetadata,
    _policy,
)
from ...encoding.frame_parts import FrameParts
from ...encoding.owned import EncodingBytes
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.outcome import Outcome, FailureReason, PrimaryOutcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...schema.validation import check_json_limits
from ...scope.shared import SharedScope
from ...scope.owner import ResourceValue
from ...scope.resource import (
    ResourceBinding,
    _OwnedEffectAcquire,
    _ReleaseEnvironment,
)


struct _ReaderState(Movable):
    var gate: BlockingSpinLock
    var phase: Int
    var expected: Optional[RpcStreamSequence]
    var awaiting_ack: Optional[RpcStreamSequence]
    var reading: Bool
    var acknowledging: Bool

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.phase = 0
        self.expected = RpcStreamSequence.first()
        self.awaiting_ack = None
        self.reading = False
        self.acknowledging = False


@fieldwise_init
struct RpcStreamReader[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
](Movable, UnsafeAuditedCapture):
    var session: ResourceValue[SharedSlot[Self.S]]
    var spec: RpcOperationSpec
    var chunk: BoxedPureCodec[Self.C, JsonValue]
    var terminal: BoxedPureCodec[Self.T, JsonValue]
    var domain_error: BoxedPureCodec[Self.E, JsonValue]
    var limits: ParseLimits
    var call: RpcCallId
    var policy: RpcEnvelopePolicy
    var state: SharedSlot[_ReaderState]
    var closed: SharedSlot[Atomic[Int]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()
        require_owned_capture[Self.C]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()

    def try_clone(self) raises MemoryError -> Self:
        var session = self.session.try_clone()
        return Self(
            session^,
            self.spec.try_clone(),
            self.chunk.try_clone(),
            self.terminal.try_clone(),
            self.domain_error.try_clone(),
            self.limits,
            self.call.try_clone(),
            self.policy.copy(),
            self.state.try_clone(),
            self.closed.try_clone(),
        )

    def next[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[
            RpcStreamError[Self.E, Self.S.Error], R
        ],
    ) -> Effect[
        RpcStreamItem[Self.C, Self.T], RpcStreamError[Self.E, Self.S.Error], R
    ]:
        return _reader_action[Self.C, Self.T, Self.E, Self.S, R, 1](
            self, construction, None
        )

    def acknowledge[
        R: HasMemory
    ](
        self,
        sequence: RpcStreamSequence,
        construction: EffectConstruction[
            RpcStreamError[Self.E, Self.S.Error], R
        ],
    ) -> Effect[NoneType, RpcStreamError[Self.E, Self.S.Error], R]:
        return _reader_action[Self.C, Self.T, Self.E, Self.S, R, 2](
            self, construction, sequence
        )

    def cancel[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[
            RpcStreamError[Self.E, Self.S.Error], R
        ],
    ) -> Effect[NoneType, RpcStreamError[Self.E, Self.S.Error], R]:
        return _reader_action[Self.C, Self.T, Self.E, Self.S, R, 3](
            self, construction, None
        )


def _memory[
    E: Movable & Deinitable, B: Movable & Deinitable
](error: MemoryError) -> RpcStreamError[E, B]:
    return RpcStreamError[E, B].memory(error)


def _transport[
    E: Movable & Deinitable, B: Movable & Deinitable
](var error: B) -> RpcStreamError[E, B]:
    return RpcStreamError[E, B].transport(error^)


def _uncertain[
    E: Movable & Deinitable, B: Movable & Deinitable
](call: RpcCallId, var error: B) -> RpcStreamError[E, B]:
    # Keep the backend cause even when checked call retention refuses.
    try:
        return RpcStreamError[E, B].request_uncertain(
            Outcome[RpcCallId, MemoryError].success(call.try_clone()), error^
        )
    except memory:
        return RpcStreamError[E, B].request_uncertain(
            Outcome[RpcCallId, MemoryError].failure(memory^), error^
        )


@fieldwise_init
struct _Close[E: Movable & Deinitable, B: Movable & Deinitable](Movable):
    var closed: SharedSlot[Atomic[Int]]
    var environment: SharedSlot[
        _ReleaseEnvironment[PreparedMemory, RpcStreamEnvironment]
    ]


def _release[
    E: Movable & Deinitable, B: Movable & Deinitable, S: RpcStreamSession
](
    capture: _Close[E, B],
    var session: SharedSlot[S],
    primary: PrimaryOutcome[RpcStreamError[E, B]],
) raises FailureReason[RpcStreamError[E, B]] -> _OwnedEffectAcquire[
    PreparedMemory, NoneType, RpcStreamError[E, B], RpcStreamEnvironment
]:
    comptime assert S.Error == B, "stream close error role must match connector"
    comptime Error = RpcStreamError[E, B]
    var memory: PreparedMemory
    var selected: PreparedMemory
    var environment: SharedSlot[
        _ReleaseEnvironment[PreparedMemory, RpcStreamEnvironment]
    ]
    try:
        memory = capture.environment.value().capture.value().try_clone()
        environment = capture.environment.try_clone()
        selected = memory.try_clone()
    except error:
        raise FailureReason[RpcStreamError[E, B]].expected(_memory[E, B](error))
    var program: Effect[NoneType, Error, RpcStreamEnvironment]
    var expected = 0
    ref closed = capture.closed._unsafe_mut_pointer()[]
    if not closed.compare_exchange(expected, 1):
        var construction = EffectConstruction[Error, RpcStreamEnvironment](
            selected^, _memory[E, B]
        )
        program = Effect[
            NoneType, Error, RpcStreamEnvironment
        ].from_result_once_with_storage(
            construction, Outcome[NoneType, Error].success(None)
        )
    else:
        var native = rebind_var[Effect[NoneType, B, RpcStreamEnvironment]](
            session.value().close()
        )
        program = native^.map_error[Error, _transport[E, B], _memory[E, B]](
            memory
        )
    return _OwnedEffectAcquire[
        PreparedMemory, NoneType, Error, RpcStreamEnvironment
    ](program^, environment^)


@fieldwise_init
struct _Input[Q: Movable & Deinitable](Movable):
    var request: Optional[Self.Q]
    var gate: BlockingSpinLock


@fieldwise_init
struct _Open[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var operation: RpcStreamOperation[Self.Q, Self.C, Self.T, Self.E]
    var call: RpcCallId
    var metadata: RpcMetadata
    var request: SharedSlot[_Input[Self.Q]]
    var policy: RpcEnvelopePolicy
    var scope: SharedScope[RpcStreamError[Self.E, Self.B]]
    var construction: EffectConstruction[RpcStreamError[Self.E, Self.B], Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            RpcStreamOperation[Self.Q, Self.C, Self.T, Self.E]
        ]()
        require_owned_capture[Self.B]()


def _encode[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
](capture: _Open[Q, C, T, E, B, R]) raises RpcStreamError[E, B] -> Tuple[
    FrameParts, _Open[Q, C, T, E, B, R]
]:
    comptime Error = RpcStreamError[E, B]
    from std.utils.lock import BlockingScopedLock

    var value: Q
    with BlockingScopedLock(capture.request._unsafe_mut_pointer()[].gate):
        if not capture.request.value().request:
            raise Error.input_consumed()
        value = capture.request._unsafe_mut_pointer()[].request.take()
    var payload: JsonValue
    try:
        payload = capture.operation.request_codec().encode_unconfigured(value)
        check_json_limits(payload, _policy(capture.operation.limits()))
    except error:
        raise Error.request_schema(error^)
    var frame: FrameParts
    var envelope: RpcEnvelope
    try:
        envelope = RpcEnvelope(
            capture.operation.spec().id.try_clone(),
            capture.operation.spec().version,
            capture.call.try_clone(),
            RpcEnvelopeKind.request(),
            None,
            payload^,
            capture.metadata.try_clone(),
        )
    except error:
        raise Error.memory(error)
    try:
        frame = envelope.encode(capture.policy, capture.construction.memory())
    except error:
        raise Error.wire(error^)
    try:
        var owned = _Open[Q, C, T, E, B, R](
            capture.operation.try_clone(),
            capture.call.try_clone(),
            capture.metadata.try_clone(),
            capture.request.try_clone(),
            capture.policy.copy(),
            capture.scope.try_clone(),
            capture.construction.try_clone(),
        )
        return (frame^, owned^)
    except error:
        raise Error.memory(error)


def _identity[
    E: Movable & Deinitable, B: Movable & Deinitable
](var error: RpcStreamError[E, B]) -> RpcStreamError[E, B]:
    return error^


@fieldwise_init
struct _Plan[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory,
](Movable):
    var input: _Open[Self.Q, Self.C, Self.T, Self.E, Self.B, Self.R]
    var frame: Optional[FrameParts]
    var closed: SharedSlot[Atomic[Int]]
    var gate: BlockingSpinLock


@fieldwise_init
struct _Output[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable
):
    var program: Effect[Self.A, Self.E, Self.R]


def _output[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](capture: _Output[A, E, R], var unit: NoneType, mut env: R) -> Effect[A, E, R]:
    try:
        return capture.program.try_clone_shared()
    except error:
        return Effect[A, E, R].refused(error^, capture.program._on_memory)


def _retain_session[
    S: RpcStreamSession
](session: SharedSlot[S]) -> Outcome[SharedSlot[S], MemoryError]:
    try:
        return Outcome[SharedSlot[S], MemoryError].success(session.try_clone())
    except error:
        return Outcome[SharedSlot[S], MemoryError].failure(error^)


def _send[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasRpcStreamConnector & Deinitable,
](
    plan: SharedSlot[_Plan[Q, C, T, E, R.Connector.Error, R]],
    var source: ResourceValue[SharedSlot[R.Connector.Session]],
    mut env: R,
) -> Effect[
    RpcStreamReader[C, T, E, R.Connector.Session],
    RpcStreamError[E, R.Connector.Error],
    R,
]:
    from std.utils.lock import BlockingScopedLock

    comptime S = R.Connector.Session
    comptime Error = RpcStreamError[E, R.Connector.Error]
    comptime Reader = RpcStreamReader[C, T, E, S]
    ref input = plan.value().input
    ref construction = input.construction
    try:
        var memory = construction.memory().try_clone()
        var held = source.with_value(_retain_session[S])
        if not held:
            return Effect[Reader, Error, R].from_result_once_with_storage(
                construction, Outcome[Reader, Error].failure(Error.ended())
            )
        var session: SharedSlot[S]
        try:
            session = held.take().take()
        except error:
            return Effect[Reader, Error, R].construction_refused(
                construction, error^
            )
        var frame: FrameParts
        with BlockingScopedLock(plan._unsafe_mut_pointer()[].gate):
            if not plan.value().frame:
                return Effect[Reader, Error, R].from_result_once_with_storage(
                    construction,
                    Outcome[Reader, Error].failure(Error.input_consumed()),
                )
            frame = plan._unsafe_mut_pointer()[].frame.take()
        var reader = Reader(
            source^,
            input.operation.spec().try_clone(),
            input.operation.chunk_codec().try_clone(),
            input.operation.terminal_codec().try_clone(),
            input.operation.error_codec().try_clone(),
            input.operation.limits(),
            input.call.try_clone(),
            input.policy.copy(),
            memory.reserve[_ReaderState]().initialize(_ReaderState()).share(),
            plan.value().closed.try_clone(),
        )
        var output = Effect[Reader, Error, R].from_result_once_with_storage(
            construction, Outcome[Reader, Error].success(reader^)
        )
        var shared_output = output._try_clone_preserving_refusal(memory)
        comptime assert (
            S.Error == R.Connector.Error
        ), "stream session error role must match connector"
        var native = rebind_var[
            Effect[NoneType, R.Connector.Error, RpcStreamEnvironment]
        ](session.value().send(frame^))
        var send = native^.map_error_with[
            RpcCallId,
            Error,
            _uncertain[E, R.Connector.Error],
            _memory[E, R.Connector.Error],
        ](input.call.try_clone(), memory)
        var bound = send^.provide_unclassified[R, retain_environment](
            RpcStreamEnvironment(env.memory().try_clone()), memory
        )
        return bound^.flat_map_with_storage[
            _Output[Reader, Error, R], Reader, _output[Reader, Error, R]
        ](construction, _Output[Reader, Error, R](shared_output^))
    except error:
        return Effect[Reader, Error, R].construction_refused(
            construction, error^
        )


def _connect[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasRpcStreamConnector & Deinitable,
](
    unused: NoneType,
    var encoded: Tuple[FrameParts, _Open[Q, C, T, E, R.Connector.Error, R]],
    mut env: R,
) -> Effect[
    RpcStreamReader[C, T, E, R.Connector.Session],
    RpcStreamError[E, R.Connector.Error],
    R,
]:
    comptime S = R.Connector.Session
    comptime B = R.Connector.Error
    comptime Error = RpcStreamError[E, B]
    comptime Reader = RpcStreamReader[C, T, E, S]
    comptime Release = _OwnedEffectAcquire[
        PreparedMemory, NoneType, Error, RpcStreamEnvironment
    ]
    var (frame, input) = encoded^
    ref construction = input.construction
    try:
        comptime assert B == B, "stream connector and session errors must match"
        var memory = construction.memory().try_clone()
        var closed = (
            memory.reserve[Atomic[Int]]().initialize(Atomic[Int](0)).share()
        )
        var release_memory = (
            memory.reserve[PreparedMemory]()
            .initialize(env.memory().try_clone())
            .share()
        )
        var release_env = (
            memory.reserve[
                _ReleaseEnvironment[PreparedMemory, RpcStreamEnvironment]
            ]()
            .initialize(
                _ReleaseEnvironment[PreparedMemory, RpcStreamEnvironment](
                    release_memory^,
                    RpcStreamEnvironment(env.memory().try_clone()),
                )
            )
            .share()
        )
        var close = _Close[E, B](closed.try_clone(), release_env^)
        var acquire = (
            env.rpc_stream_connector()
            .open()
            .map_error[Error, _transport[E, B], _memory[E, B]](memory)
        )
        var provided = acquire^.provide_unclassified[R, retain_environment](
            RpcStreamEnvironment(env.memory().try_clone()), memory
        )
        comptime Binding = ResourceBinding[
            _Close[E, B], SharedSlot[S], Error, R, Release, _release[E, B, S]
        ]
        var binding = Binding.new(provided^, close^, memory)
        var acquisition = binding.acquire_scoped_with_storage(
            construction, input.scope
        )
        var selected = construction.try_clone()
        var plan = (
            memory.reserve[_Plan[Q, C, T, E, B, R]]()
            .initialize(
                _Plan[Q, C, T, E, B, R](
                    input^, frame^, closed^, BlockingSpinLock()
                )
            )
            .share()
        )
        return acquisition^.flat_map_with_storage[
            SharedSlot[_Plan[Q, C, T, E, B, R]], Reader, _send[Q, C, T, E, R]
        ](selected, plan^)
    except error:
        return Effect[Reader, Error, R].construction_refused(
            construction, error^
        )


@fieldwise_init
struct RpcStreamClient[
    Q: Movable & Deinitable,
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
](Movable):
    var operation: RpcStreamOperation[Self.Q, Self.C, Self.T, Self.E]
    var policy: RpcEnvelopePolicy

    @staticmethod
    def new(
        var operation: RpcStreamOperation[Self.Q, Self.C, Self.T, Self.E],
        policy: RpcEnvelopePolicy,
    ) -> Self:
        return Self(operation^, policy.copy())

    def open[
        R: HasMemory & HasRpcStreamConnector & Deinitable
    ](
        self,
        construction: EffectConstruction[RpcStreamError[Self.E, Self.B], R],
        scope: SharedScope[RpcStreamError[Self.E, Self.B]],
        var request: Self.Q,
        var call: RpcCallId,
        var metadata: RpcMetadata,
    ) -> Effect[
        RpcStreamReader[Self.C, Self.T, Self.E, R.Connector.Session],
        RpcStreamError[Self.E, Self.B],
        R,
    ] where (
        R.Connector.Error == Self.B
    ):
        comptime Error = RpcStreamError[Self.E, Self.B]
        comptime Reader = RpcStreamReader[
            Self.C, Self.T, Self.E, R.Connector.Session
        ]
        comptime Capture = _Open[Self.Q, Self.C, Self.T, Self.E, Self.B, R]
        try:
            var input = (
                construction.memory()
                .reserve[_Input[Self.Q]]()
                .initialize(_Input[Self.Q](request^, BlockingSpinLock()))
                .share()
            )
            var capture = Capture(
                self.operation.try_clone(),
                call^,
                metadata^,
                input^,
                self.policy.copy(),
                scope.try_clone(),
                construction.try_clone(),
            )
            var encode = Effect[
                Tuple[FrameParts, Capture], Error, R
            ].try_sync_with_storage[
                Capture,
                Error,
                _encode[Self.Q, Self.C, Self.T, Self.E, Self.B, R],
                _identity[Self.E, Self.B],
            ](
                construction, capture^
            )
            var same = rebind_var[
                Effect[
                    Tuple[
                        FrameParts,
                        _Open[
                            Self.Q, Self.C, Self.T, Self.E, R.Connector.Error, R
                        ],
                    ],
                    RpcStreamError[Self.E, R.Connector.Error],
                    R,
                ]
            ](encode^)
            var result = same^.flat_map_with_storage[
                NoneType, Reader, _connect[Self.Q, Self.C, Self.T, Self.E, R]
            ](
                rebind_var[
                    EffectConstruction[
                        RpcStreamError[Self.E, R.Connector.Error], R
                    ]
                ](construction.try_clone()),
                None,
            )
            return rebind_var[Effect[Reader, Error, R]](result^)
        except error:
            return Effect[Reader, Error, R].construction_refused(
                construction, error^
            )


# Each evaluation owns a distinct claim ticket. Cloned readers share only the
# protocol state and close identity; rejected contenders never release a winner.
from .types import RpcStreamItem, RpcStreamSequence
from ...scope.finalization import ensuring_with_storage
from ...runtime.poll import PendingOperation, RunContext
from ...core.outcome import Defect, LibraryDefect
from ...schema.document import growing_document
from ...schema.json import ValueKind
from ...encoding.frame import complete_frames
from ..wire import decode_envelope, RpcWireError

comptime _ActionValue[
    C: Movable & Deinitable, T: Movable & Deinitable, kind: Int
] = RpcStreamItem[C, T] if kind == 1 else NoneType


@fieldwise_init
struct _Action[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
    R: HasMemory,
    kind: Int,
](Movable):
    var reader: RpcStreamReader[Self.C, Self.T, Self.E, Self.S]
    var construction: EffectConstruction[
        RpcStreamError[Self.E, Self.S.Error], Self.R
    ]
    var sequence: Optional[RpcStreamSequence]


@fieldwise_init
struct _Invocation[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
    R: HasMemory,
    kind: Int,
](Movable):
    var action: _Action[Self.C, Self.T, Self.E, Self.S, Self.R, Self.kind]
    var close: _Close[Self.E, Self.S.Error]
    var claimed: Bool


def _claim[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
    R: HasMemory,
    kind: Int,
](
    invocation: SharedSlot[_Invocation[C, T, E, S, R, kind]]
) raises RpcStreamError[E, S.Error] -> NoneType:
    from std.utils.lock import BlockingScopedLock

    comptime Error = RpcStreamError[E, S.Error]
    var state = invocation.value().action.reader.state._unsafe_mut_pointer()
    with BlockingScopedLock(state[].gate):
        if state[].phase == 1:
            raise Error.ended()
        if state[].phase == 2:
            raise Error.cancelled()
        if state[].phase == 3:
            raise Error.failed()
        comptime if kind == 1:
            if state[].awaiting_ack:
                raise Error.acknowledgement_required(
                    state[].awaiting_ack.value()
                )
            if state[].reading:
                raise Error.concurrent_read()
            state[].reading = True
        elif kind == 2:
            if state[].acknowledging:
                raise Error.concurrent_acknowledgement()
            if not state[].awaiting_ack:
                raise Error.no_acknowledgement_pending()
            var expected = state[].awaiting_ack.value()
            if not invocation.value().action.sequence:
                raise Error.missing_sequence()
            var actual = invocation.value().action.sequence.value()
            if expected != actual:
                raise Error.sequence_mismatch(expected, actual)
            state[].acknowledging = True
        else:
            state[].phase = 2
        invocation._unsafe_mut_pointer()[].claimed = True
    return None


def _failed[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
](reader: RpcStreamReader[C, T, E, S]):
    from std.utils.lock import BlockingScopedLock

    var state = reader.state._unsafe_mut_pointer()
    with BlockingScopedLock(state[].gate):
        state[].phase = 3


def _decode_next[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
](
    reader: RpcStreamReader[C, T, E, S],
    bytes: EncodingBytes,
    memory: PreparedMemory,
) raises RpcStreamError[E, S.Error] -> RpcStreamItem[C, T]:
    from std.utils.lock import BlockingScopedLock

    comptime Error = RpcStreamError[E, S.Error]
    comptime Item = RpcStreamItem[C, T]
    var frames: type_of(complete_frames(bytes.as_slice(), reader.policy.frame))
    var envelope: RpcEnvelope
    try:
        frames = complete_frames(bytes.as_slice(), reader.policy.frame)
    except error:
        _failed(reader)
        raise Error.wire(RpcWireError.frame(error^))
    if frames.count != 1:
        _failed(reader)
        raise Error.wire(RpcWireError.invalid_envelope())
    try:
        envelope = decode_envelope(frames.payload, reader.policy, memory)
    except error:
        _failed(reader)
        raise Error.wire(error^)
    if envelope.call != reader.call:
        _failed(reader)
        raise Error.correlation_mismatch()
    if (
        envelope.operation != reader.spec.id
        or envelope.version != reader.spec.version
    ):
        _failed(reader)
        raise Error.operation_mismatch()
    var state = reader.state._unsafe_mut_pointer()
    if envelope.kind.tag() == RpcEnvelopeKind.StreamChunk:
        if not envelope.sequence:
            _failed(reader)
            raise Error.missing_sequence()
        var sequence = envelope.sequence.value()
        var checked: RpcStreamSequence
        try:
            checked = RpcStreamSequence(sequence)
        except error:
            _failed(reader)
            raise Error.wire(error^)
        var value: C
        try:
            check_json_limits(envelope.payload, _policy(reader.limits))
            value = reader.chunk.decode_unconfigured(envelope.payload)
        except issue:
            _failed(reader)
            raise Error.chunk_schema(issue^)
        with BlockingScopedLock(state[].gate):
            if state[].phase != 0:
                raise Error.cancelled()
            if not state[].expected:
                state[].phase = 3
                raise Error.sequence_exhausted()
            var expected = state[].expected.value()
            if expected != checked:
                state[].phase = 3
                raise Error.sequence_mismatch(expected, checked)
            state[].expected = checked.next()
            state[].awaiting_ack = checked
        return Item.chunk(checked, value^)
    if envelope.kind.tag() == RpcEnvelopeKind.StreamEnd:
        var value: T
        try:
            check_json_limits(envelope.payload, _policy(reader.limits))
            value = reader.terminal.decode_unconfigured(envelope.payload)
        except issue:
            _failed(reader)
            raise Error.terminal_schema(issue^)
        with BlockingScopedLock(state[].gate):
            if state[].phase != 0:
                raise Error.cancelled()
            state[].phase = 1
        return Item.terminal(value^)
    if envelope.kind.is_domain_error():
        var error: E
        try:
            check_json_limits(envelope.payload, _policy(reader.limits))
            error = reader.domain_error.decode_unconfigured(envelope.payload)
        except issue:
            _failed(reader)
            raise Error.error_schema(issue^)
        with BlockingScopedLock(state[].gate):
            if state[].phase != 0:
                raise Error.cancelled()
            state[].phase = 1
        raise Error.domain(error^)
    _failed(reader)
    raise Error.unexpected_kind(envelope.kind.copy())


def _received[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
    R: HasMemory,
](
    invocation: SharedSlot[_Invocation[C, T, E, S, R, 1]],
    var bytes: Optional[EncodingBytes],
    mut env: R,
) -> Effect[RpcStreamItem[C, T], RpcStreamError[E, S.Error], R]:
    comptime Error = RpcStreamError[E, S.Error]
    comptime Item = RpcStreamItem[C, T]
    ref action = invocation.value().action
    var result: Outcome[Item, Error]
    if not bytes:
        result = .failure(Error.disconnected())
    else:
        try:
            result = .success(
                _decode_next(action.reader, bytes.value(), env.memory())
            )
        except error:
            result = .failure(error^)
    return Effect[Item, Error, R].from_result_once_with_storage(
        action.construction, result^
    )


def _control_frame[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
](
    reader: RpcStreamReader[C, T, E, S],
    kind: RpcEnvelopeKind,
    sequence: Optional[UInt64],
    memory: PreparedMemory,
) raises RpcStreamError[E, S.Error] -> FrameParts:
    comptime Error = RpcStreamError[E, S.Error]
    var null: JsonValue
    try:
        var document = growing_document(memory)
        var root = document.make(ValueKind.null, 1, "".as_bytes())
        null = document^.finish(root)
    except issue:
        raise Error.wire(RpcWireError.json(issue^))
    var envelope: RpcEnvelope
    try:
        envelope = RpcEnvelope(
            reader.spec.id.try_clone(),
            reader.spec.version,
            reader.call.try_clone(),
            kind.copy(),
            sequence,
            null^,
            RpcMetadata.empty(memory),
        )
    except error:
        raise Error.memory(error)
    try:
        return envelope.encode(reader.policy, memory)
    except error:
        raise Error.wire(error^)


def _send_failed[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
    R: HasMemory,
    kind: Int,
](
    invocation: SharedSlot[_Invocation[C, T, E, S, R, kind]],
    var source: S.Error,
) -> RpcStreamError[E, S.Error]:
    comptime Error = RpcStreamError[E, S.Error]
    comptime if kind == 3:
        return Error.cancellation_uncertain(source^)
    else:
        _failed(invocation.value().action.reader)
        var call: Outcome[RpcCallId, MemoryError]
        try:
            call = .success(invocation.value().action.reader.call.try_clone())
        except error:
            call = .failure(error^)
        return Error.acknowledgement_uncertain(
            call^,
            invocation.value().action.sequence.or_else(
                RpcStreamSequence.first()
            ),
            source^,
        )


def _acknowledged[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
    R: HasMemory,
    kind: Int,
](
    invocation: SharedSlot[_Invocation[C, T, E, S, R, kind]], var unit: NoneType
) -> NoneType:
    from std.utils.lock import BlockingScopedLock

    comptime if kind == 2:
        var state = invocation.value().action.reader.state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            state[].awaiting_ack = None
    return None


def _perform[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
    R: HasMemory,
    kind: Int,
](
    invocation: SharedSlot[_Invocation[C, T, E, S, R, kind]],
    var unit: NoneType,
    mut env: R,
) -> Effect[_ActionValue[C, T, kind], RpcStreamError[E, S.Error], R]:
    comptime Error = RpcStreamError[E, S.Error]
    comptime A = _ActionValue[C, T, kind]
    ref action = invocation.value().action
    ref construction = action.construction
    try:
        var memory = construction.memory().try_clone()
        var held = action.reader.session.with_value(_retain_session[S])
        if not held:
            return Effect[A, Error, R].from_result_once_with_storage(
                construction, Outcome[A, Error].failure(Error.ended())
            )
        var session = held.take().take()
        comptime if kind == 1:
            var native = (
                session.value()
                .receive_frame()
                .map_error[Error, _transport[E, S.Error], _memory[E, S.Error]](
                    memory
                )
            )
            var receive = native^.provide_unclassified[R, retain_environment](
                RpcStreamEnvironment(env.memory().try_clone()), memory
            )
            comptime assert (
                A == RpcStreamItem[C, T]
            ), "read action returns an ordered stream item"
            comptime assert (
                kind == 1
            ), "read invocation retains its exact static action role"
            var read = rebind_var[SharedSlot[_Invocation[C, T, E, S, R, 1]]](
                invocation.try_clone()
            )
            var result = receive^.flat_map_with_storage[
                SharedSlot[_Invocation[C, T, E, S, R, 1]],
                RpcStreamItem[C, T],
                _received[C, T, E, S, R],
            ](construction, read^)
            return rebind_var[Effect[A, Error, R]](result^)
        else:
            var frame: FrameParts
            try:
                frame = _control_frame(
                    action.reader,
                    RpcEnvelopeKind.acknowledge() if kind
                    == 2 else RpcEnvelopeKind.cancel(),
                    Optional[UInt64](action.sequence.value().value()) if kind
                    == 2
                    and action.sequence else None,
                    env.memory(),
                )
            except error:
                return Effect[A, Error, R].from_result_once_with_storage(
                    construction, Outcome[A, Error].failure(error^)
                )
            var native = (
                session.value()
                .send(frame^)
                .map_error_with[
                    SharedSlot[_Invocation[C, T, E, S, R, kind]],
                    Error,
                    _send_failed[C, T, E, S, R, kind],
                    _memory[E, S.Error],
                ](invocation.try_clone(), memory)
            )
            var send = native^.provide_unclassified[R, retain_environment](
                RpcStreamEnvironment(env.memory().try_clone()), memory
            )
            comptime assert A == NoneType, "control actions return unit"
            var result = send^.map_with_storage[
                SharedSlot[_Invocation[C, T, E, S, R, kind]],
                NoneType,
                _acknowledged[C, T, E, S, R, kind],
            ](construction, invocation.try_clone())
            return rebind_var[Effect[A, Error, R]](result^)
    except error:
        return Effect[A, Error, R].construction_refused(construction, error^)


@fieldwise_init
struct _ReaderCleanup[Error: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Error]
    var close: Optional[
        _OwnedEffectAcquire[
            PreparedMemory, NoneType, Self.Error, RpcStreamEnvironment
        ]
    ]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Error]()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.done:
            return None
        if self.close:
            var ready = self.close.value().poll(context)
            if ready:
                self.done = True
            return ready^
        self.done = True
        return Outcome[NoneType, Self.E].success(None)

    def request_interrupt(mut self):
        if self.close and not self.done:
            self.close.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Outcome[NoneType, Self.E]:
        self.done = True
        if self.close:
            return self.close.value().settle_driver_loss_outcome()
        return Outcome[NoneType, Self.E].success(None)

    def settle_driver_loss(mut self) -> Self.E:
        var settled = self.settle_driver_loss_outcome()
        try:
            _ = settled^.take()
        except reason:
            return reason^
        return self.driver_lost()


def _action_cleanup[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
    R: HasMemory,
    kind: Int,
](
    invocation: SharedSlot[_Invocation[C, T, E, S, R, kind]],
    primary: PrimaryOutcome[RpcStreamError[E, S.Error]],
    mut env: R,
) raises FailureReason[RpcStreamError[E, S.Error]] -> _ReaderCleanup[
    RpcStreamError[E, S.Error]
]:
    from std.utils.lock import BlockingScopedLock

    comptime Error = RpcStreamError[E, S.Error]
    comptime Op = _ReaderCleanup[Error]
    ref action = invocation.value().action
    if invocation.value().claimed:
        var state = action.reader.state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            comptime if kind == 1:
                state[].reading = False
            elif kind == 2:
                state[].acknowledging = False
    if kind == 3 or (invocation.value().claimed and not primary.is_success()):
        var held = action.reader.session.with_value(_retain_session[S])
        if held:
            var session: SharedSlot[S]
            try:
                session = held.take().take()
            except error:
                raise FailureReason[Error].expected(Error.memory(error))
            return Op(
                _release[E, S.Error, S](
                    invocation.value().close, session^, primary
                ),
                False,
            )
    return Op(None, False)


def _start_action[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
    R: HasMemory,
    kind: Int,
](
    action: _Action[C, T, E, S, R, kind], var unit: NoneType, mut env: R
) -> Effect[_ActionValue[C, T, kind], RpcStreamError[E, S.Error], R]:
    comptime Error = RpcStreamError[E, S.Error]
    comptime A = _ActionValue[C, T, kind]
    comptime Invocation = _Invocation[C, T, E, S, R, kind]
    comptime Op = _ReaderCleanup[Error]
    ref construction = action.construction
    try:
        var memory = env.memory().try_clone()
        var selected = (
            memory.reserve[PreparedMemory]()
            .initialize(memory.try_clone())
            .share()
        )
        var environment = (
            memory.reserve[
                _ReleaseEnvironment[PreparedMemory, RpcStreamEnvironment]
            ]()
            .initialize(
                _ReleaseEnvironment[PreparedMemory, RpcStreamEnvironment](
                    selected^, RpcStreamEnvironment(memory.try_clone())
                )
            )
            .share()
        )
        var close = _Close[E, S.Error](
            action.reader.closed.try_clone(), environment^
        )
        var held = _Action[C, T, E, S, R, kind](
            action.reader.try_clone(), construction.try_clone(), action.sequence
        )
        var invocation = (
            memory.reserve[Invocation]()
            .initialize(Invocation(held^, close^, False))
            .share()
        )
        var claim = Effect[NoneType, Error, R].try_sync_with_storage[
            SharedSlot[Invocation],
            Error,
            _claim[C, T, E, S, R, kind],
            _identity[E, S.Error],
        ](construction, invocation.try_clone())
        var body = claim^.flat_map_with_storage[
            SharedSlot[Invocation], A, _perform[C, T, E, S, R, kind]
        ](construction, invocation.try_clone())
        return ensuring_with_storage[
            SharedSlot[Invocation],
            A,
            Error,
            R,
            Op,
            _action_cleanup[C, T, E, S, R, kind],
        ](construction, body^, invocation^)
    except error:
        return Effect[A, Error, R].construction_refused(construction, error^)


def _unit(value: NoneType) -> NoneType:
    return None


def _reader_action[
    C: Movable & Deinitable,
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    S: RpcStreamSession,
    R: HasMemory,
    kind: Int,
](
    reader: RpcStreamReader[C, T, E, S],
    construction: EffectConstruction[RpcStreamError[E, S.Error], R],
    sequence: Optional[RpcStreamSequence],
) -> Effect[_ActionValue[C, T, kind], RpcStreamError[E, S.Error], R]:
    comptime Error = RpcStreamError[E, S.Error]
    comptime A = _ActionValue[C, T, kind]
    comptime Action = _Action[C, T, E, S, R, kind]
    try:
        var action = Action(
            reader.try_clone(), construction.try_clone(), sequence
        )
        var unit = Effect[NoneType, Error, R].sync_with_storage[
            NoneType, _unit
        ](construction, None)
        var result = unit^.flat_map_with_storage[
            Action, A, _start_action[C, T, E, S, R, kind]
        ](construction, action^)
        comptime if kind == 3:
            return result^.uninterruptible_with_storage(construction)
        else:
            return result^
    except error:
        return Effect[A, Error, R].construction_refused(construction, error^)
