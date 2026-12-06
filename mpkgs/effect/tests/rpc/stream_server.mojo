"""Actual request/chunk/ACK/terminal and rejected ACK scoped-close contracts."""
from std.testing import assert_equal, assert_true
from effect.rpc.streaming.server import RpcStreamServer, RpcStreamServerError
from effect.rpc.streaming.types import (
    RpcStreamSession,
    RpcStreamEnvironment,
    RpcStreamOperation,
)
from effect.rpc.streaming.handler import RpcStreamHandler, RpcStreamContext
from effect.rpc.streaming.producer import RpcStreamProducer, RpcProduced
from effect.rpc.definition import OperationId, RpcVersion, RpcCallId
from effect.rpc.wire import (
    RpcEnvelope,
    RpcEnvelopeKind,
    RpcEnvelopePolicy,
    RpcMetadata,
    _freeze,
)
from effect.encoding.frame import FramePolicy
from effect.encoding.frame_parts import FrameParts
from effect.encoding.owned import EncodingBytes
from effect.core.computation import Effect, EffectConstruction, Exit
from effect.core.outcome import Outcome, FailureReason
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    MemoryPlan,
)
from effect.memory.buffer import PreparedValues
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from effect.memory.frames import RunFrames
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.schema.scalar import json_i64
from effect.schema.json import JsonParser, JsonValue
from effect.schema.context import ParseLimits
from effect.rpc.wire import _policy
from stream_handler import Value, codec, Environment


@fieldwise_init
struct Backend(Movable):
    var code: Int


@fieldwise_init
struct Facts(Movable):
    var incoming: PreparedValues[EncodingBytes]
    var outgoing: PreparedValues[EncodingBytes]
    var pulls: Int
    var closes: Int
    var ack_delivered: Bool


comptime ServerError = RpcStreamServerError[Value[4], Backend]
comptime Produced = RpcProduced[Value[2], Value[3]]
comptime Producer = RpcStreamProducer[Value[2], Value[3], Value[4], Environment]


def backend_memory(error: MemoryError) -> Backend:
    return Backend(error.code)


def capacity(error: MemoryError) -> ServerError:
    return ServerError.memory(error)


def domain_memory(error: MemoryError) -> Value[4]:
    return Value[4](Int64(error.code))


@fieldwise_init
struct Send(Movable):
    var facts: SharedSlot[Facts]
    var frame: Optional[FrameParts]


@fieldwise_init
struct Session(RpcStreamSession):
    comptime Error = Backend
    var facts: SharedSlot[Facts]
    var memory: PreparedMemory

    @staticmethod
    def sent(
        owner: SharedSlot[Send], mut env: RpcStreamEnvironment
    ) -> Exit[NoneType, Backend]:
        var pointer = owner._unsafe_mut_pointer()
        if not pointer[].frame:
            return .failure(FailureReason[Backend].expected(Backend(-1)))
        var frame = pointer[].frame.take()
        var bytes: EncodingBytes
        try:
            bytes = frame^.into_bytes()
        except:
            return .failure(FailureReason[Backend].expected(Backend(-2)))
        try:
            pointer[].facts._unsafe_mut_pointer()[].outgoing.append(bytes^)
        except error:
            return .failure(
                FailureReason[Backend].expected(Backend(error.code))
            )
        return .success(None)

    def send(
        self, var frame: FrameParts
    ) -> Effect[NoneType, Backend, RpcStreamEnvironment]:
        try:
            var construction = EffectConstruction[
                Backend, RpcStreamEnvironment
            ](self.memory.try_clone(), backend_memory)
            var owner = (
                self.memory.reserve[Send]()
                .initialize(Send(self.facts.try_clone(), frame^))
                .share()
            )
            return .leaf_reason_with_storage[SharedSlot[Send], Self.sent](
                construction, owner^
            )
        except error:
            return .refused(error^, backend_memory)

    @staticmethod
    def received(
        facts: SharedSlot[Facts], mut env: RpcStreamEnvironment
    ) -> Exit[Optional[EncodingBytes], Backend]:
        var pointer = facts._unsafe_mut_pointer()
        if len(pointer[].outgoing) > 0:
            pointer[].ack_delivered = True
        return .success(pointer[].incoming.pop_front())

    def receive_frame(
        self,
    ) -> Effect[Optional[EncodingBytes], Backend, RpcStreamEnvironment]:
        try:
            var construction = EffectConstruction[
                Backend, RpcStreamEnvironment
            ](self.memory.try_clone(), backend_memory)
            return .leaf_reason_with_storage[SharedSlot[Facts], Self.received](
                construction, self.facts.try_clone()
            )
        except error:
            return .refused(error^, backend_memory)

    @staticmethod
    def closed(
        facts: SharedSlot[Facts], mut env: RpcStreamEnvironment
    ) -> Exit[NoneType, Backend]:
        facts._unsafe_mut_pointer()[].closes += 1
        return .success(None)

    def close(self) -> Effect[NoneType, Backend, RpcStreamEnvironment]:
        try:
            var construction = EffectConstruction[
                Backend, RpcStreamEnvironment
            ](self.memory.try_clone(), backend_memory)
            return .leaf_reason_with_storage[SharedSlot[Facts], Self.closed](
                construction, self.facts.try_clone()
            )
        except error:
            return .refused(error^, backend_memory)


@fieldwise_init
struct Pull(Movable, def() -> Effect[Produced, Value[4], Environment]):
    var facts: SharedSlot[Facts]
    var memory: PreparedMemory

    @staticmethod
    def next(
        facts: SharedSlot[Facts], mut env: Environment
    ) -> Exit[Produced, Value[4]]:
        var pointer = facts._unsafe_mut_pointer()
        if pointer[].pulls > 0 and not pointer[].ack_delivered:
            return .failure(FailureReason[Value[4]].expected(Value[4](-101)))
        pointer[].pulls += 1
        if pointer[].pulls == 1:
            return .success(Produced.chunk(Value[2](5)))
        return .success(Produced.terminal(Value[3](6)))

    def __call__(self) -> Effect[Produced, Value[4], Environment]:
        try:
            var construction = EffectConstruction[Value[4], Environment](
                self.memory.try_clone(), domain_memory
            )
            return .leaf_reason_with_storage[SharedSlot[Facts], Self.next](
                construction, self.facts.try_clone()
            )
        except error:
            return .refused(error^, domain_memory)


@fieldwise_init
struct Open(
    Movable,
    def(
        var Value[1], var RpcStreamContext
    ) -> Effect[Producer, Value[4], Environment],
):
    var facts: SharedSlot[Facts]
    var memory: PreparedMemory

    def __call__(
        self, var request: Value[1], var context: RpcStreamContext
    ) -> Effect[Producer, Value[4], Environment]:
        try:
            var construction = EffectConstruction[Value[4], Environment](
                self.memory.try_clone(), domain_memory
            )
            var producer = Producer.new(
                Pull(self.facts.try_clone(), self.memory.try_clone()),
                self.memory,
            )
            return .from_result_once_with_storage(
                construction, Outcome[Producer, Value[4]].success(producer^)
            )
        except error:
            return .refused(error^, domain_memory)


def case_run(prefetched: Bool, bad_ack: Bool) raises:
    var memory = PreparedMemory(4096, 65536)
    var cleanup_frames = PreparedMemory(1024, 65536)
    var env = Environment(memory.try_clone())
    var plan = MemoryPlan(16 * 1024 * 1024)
    var cleanup = PreparedCleanupConfig[ServerError].new(
        PreparedCleanupPool[ServerError].prepare(plan, 16, 16),
        cleanup_frames.try_clone(),
    )
    var scopes = PreparedScopePool[ServerError].prepare(
        plan, 4, PreparedScopeLimits(8, 2), memory
    )
    scopes = scopes^.with_cleanup(cleanup^)
    var execution = PreparedScopedExecution[ServerError].try_new(
        scopes, RunFrames(memory.try_clone(), cleanup_frames.try_clone())
    )
    var construction = EffectConstruction[ServerError, Environment](
        memory.try_clone(), capacity
    )
    var id: OperationId
    var name = _freeze("stream-server".as_bytes(), memory)
    try:
        id = OperationId.from_bytes(name^)
    except:
        raise Error("id")
    var call: RpcCallId
    var call_name = _freeze("call".as_bytes(), memory)
    try:
        call = RpcCallId.from_bytes(call_name^)
    except:
        raise Error("call")
    var version: RpcVersion
    try:
        version = RpcVersion(1)
    except:
        raise Error("version")
    var limits = ParseLimits(8192, 16, 128, 16, 64)
    var frame: FramePolicy
    try:
        frame = FramePolicy(8192)
    except:
        raise Error("frame")
    var policy = RpcEnvelopePolicy(frame^, limits)
    var operation = RpcStreamOperation[
        Value[1], Value[2], Value[3], Value[4]
    ].new(
        id^,
        version,
        codec[1](memory),
        codec[2](memory),
        codec[3](memory),
        codec[4](memory),
        limits,
    )
    var scalar: type_of(json_i64(memory))
    try:
        scalar = json_i64(memory)
    except:
        raise Error("scalar")
    var request_payload: JsonValue
    var null_payload: JsonValue
    try:
        request_payload = scalar.encode_ref(Int64(4))
        null_payload = JsonParser(memory).parse(
            "null".as_bytes(), _policy(limits)
        )
    except:
        raise Error("payload")
    var request = RpcEnvelope(
        operation.spec().id.try_clone(),
        version,
        call.try_clone(),
        RpcEnvelopeKind.request(),
        None,
        request_payload^,
        RpcMetadata.empty(memory),
    )
    var ack = RpcEnvelope(
        operation.spec().id.try_clone(),
        version,
        call.try_clone(),
        RpcEnvelopeKind.acknowledge(),
        UInt64(2) if bad_ack else UInt64(1),
        null_payload^,
        RpcMetadata.empty(memory),
    )
    var request_frame: FrameParts
    var ack_frame: FrameParts
    try:
        request_frame = request.encode(policy, memory)
        ack_frame = ack.encode(policy, memory)
    except:
        raise Error("frames")
    var request_bytes: Optional[EncodingBytes]
    var ack_bytes: EncodingBytes
    try:
        request_bytes = request_frame^.into_bytes()
        ack_bytes = ack_frame^.into_bytes()
    except:
        raise Error("bytes")
    var incoming = PreparedValues[EncodingBytes](memory, 2)
    if not prefetched:
        incoming.append(request_bytes.take())
    incoming.append(ack_bytes^)
    var facts = (
        memory.reserve[Facts]()
        .initialize(
            Facts(
                incoming^, PreparedValues[EncodingBytes](memory, 2), 0, 0, False
            )
        )
        .share()
    )
    var session = (
        memory.reserve[Session]()
        .initialize(Session(facts.try_clone(), memory.try_clone()))
        .share()
    )
    var handler = RpcStreamHandler[
        Value[1], Value[2], Value[3], Value[4], Environment
    ].new(operation^, Open(facts.try_clone(), memory.try_clone()), memory)
    var server = RpcStreamServer[
        Value[1], Value[2], Value[3], Value[4], Environment
    ].new(handler^, policy)
    var serving: Effect[NoneType, ServerError, Environment]
    if prefetched:
        serving = server.serve_prefetched[Session](
            construction, execution, session, request_bytes.take()
        )
    else:
        serving = server.serve[Session](construction, execution, session)
    assert_equal(facts.value().pulls, 0)
    var outcome = serving._unsafe_run_exit(env)
    var rejected = False
    try:
        _ = outcome^.take()
    except reason:
        try:
            rejected = reason^.take_expected().is_sequence_mismatch()
        except:
            raise Error("unexpected failure")
    assert_equal(rejected, bad_ack)
    assert_equal(facts.value().closes, 1)
    assert_equal(facts.value().pulls, 1 if bad_ack else 2)
    assert_equal(len(facts.value().outgoing), 1 if bad_ack else 2)


def main() raises:
    case_run(False, False)
    case_run(True, False)
    case_run(False, True)
