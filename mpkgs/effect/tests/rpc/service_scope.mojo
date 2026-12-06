"""Inline acquisition resources remain alive through the complete handler."""
from std.testing import assert_true, assert_equal
from effect.rpc.middleware.service import (
    RpcServiceMiddleware,
    RpcServiceMiddlewareError,
    RpcServiceMiddlewareExecution,
    RpcProtocolGroup,
)
from effect.core.computation import Effect, EffectConstruction, Exit, HasMemory
from effect.core.outcome import Outcome, FailureReason, PrimaryOutcome
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    SharedSlot,
)
from effect.scope.shared import SharedScope
from middleware import execution


@fieldwise_init
struct Stats(Movable):
    var alive: Bool
    var released: Int
    var handled: Int


@fieldwise_init
struct Service(Movable):
    var stats: SharedSlot[Stats]


@fieldwise_init
struct Env(HasMemory, Movable):
    var memory_value: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_value


@fieldwise_init
struct HandlerEnv(HasMemory, Movable):
    var memory_value: PreparedMemory
    var service: SharedSlot[Service]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_value


comptime Combined = RpcServiceMiddlewareError[Int64, Int64]


def capacity(error: MemoryError) -> Int64:
    return Int64(error.code)


def combined_capacity(error: MemoryError) -> Combined:
    return .acquire(Int64(error.code))


@fieldwise_init
struct Release(
    Movable, def(PrimaryOutcome[Int64]) raises FailureReason[Int64] -> None
):
    var stats: SharedSlot[Stats]

    def __call__(
        self, primary: PrimaryOutcome[Int64]
    ) raises FailureReason[Int64]:
        var pointer = self.stats._unsafe_mut_pointer()
        pointer[].alive = False
        pointer[].released += 1


@fieldwise_init
struct Acquire(Movable):
    var scope: SharedScope[Int64]
    var stats: SharedSlot[Stats]
    var storage: PreparedMemory


@fieldwise_init
struct Body(Movable, def(SharedScope[Int64]) -> Effect[Service, Int64, Env]):
    var construction: EffectConstruction[Int64, Env]
    var stats: SharedSlot[Stats]

    @staticmethod
    def acquire(capture: Acquire, mut env: Env) -> Exit[Service, Int64]:
        var held: SharedSlot[Stats]
        try:
            held = capture.stats.try_clone()
        except error:
            return .failure(FailureReason[Int64].expected(capacity(error)))
        try:
            capture.scope.add_finalizer(capture.storage, Release(held^))
        except reason:
            return .failure(reason^)
        capture.stats._unsafe_mut_pointer()[].alive = True
        try:
            return .success(Service(capture.stats.try_clone()))
        except error:
            return .failure(FailureReason[Int64].expected(capacity(error)))

    def __call__(
        self, scope: SharedScope[Int64]
    ) -> Effect[Service, Int64, Env]:
        try:
            return .leaf_reason_with_storage[Acquire, Self.acquire](
                self.construction,
                Acquire(
                    scope.try_clone(),
                    self.stats.try_clone(),
                    self.construction.memory().try_clone(),
                ),
            )
        except error:
            return .construction_refused(self.construction, error^)


@fieldwise_init
struct Connect(
    Movable, def(var SharedSlot[Service], Env) raises MemoryError -> HandlerEnv
):
    def __call__(
        self, var service: SharedSlot[Service], env: Env
    ) raises MemoryError -> HandlerEnv:
        return HandlerEnv(env.memory().try_clone(), service^)


@fieldwise_init
struct Handler(Movable, def(var Int64) -> Effect[Int64, Int64, HandlerEnv]):
    var construction: EffectConstruction[Int64, HandlerEnv]

    @staticmethod
    def call(input: Int64, mut env: HandlerEnv) -> Outcome[Int64, Int64]:
        var pointer = env.service.value().stats._unsafe_mut_pointer()
        if not pointer[].alive:
            return .failure(-100)
        pointer[].handled += 1
        return .success(input + 1)

    def __call__(self, var input: Int64) -> Effect[Int64, Int64, HandlerEnv]:
        try:
            var memory = self.construction.memory().try_clone()
            return .leaf[Int64, Self.call, capacity](input, memory)
        except error:
            return .construction_refused(self.construction, error^)


def inline_case() raises:
    var memory = PreparedMemory(2048, 65536)
    var cleanup_memory = PreparedMemory(1024, 65536)
    var plan = MemoryPlan(16 * 1024 * 1024)
    var stats = memory.reserve[Stats]().initialize(Stats(False, 0, 0)).share()
    var source = EffectConstruction[Int64, Env](memory.try_clone(), capacity)
    var selected = EffectConstruction[Combined, Env](
        memory.try_clone(), combined_capacity
    )
    var resources = RpcServiceMiddlewareExecution[Int64, Int64, Env](
        selected.try_clone(),
        execution[Combined](plan, memory, cleanup_memory),
        source.try_clone(),
        execution[Int64](plan, memory, cleanup_memory),
    )
    var middleware = RpcServiceMiddleware[Service, Int64, Env].from_body(
        Body(source.try_clone(), stats.try_clone()), memory
    )
    var handler = Handler(
        EffectConstruction[Int64, HandlerEnv](memory.try_clone(), capacity)
    )
    var recipe = middleware.apply(resources, Connect(), handler^, Int64(7))
    assert_true(not stats.value().alive)
    var env = Env(memory.try_clone())
    var outcome = recipe._unsafe_run_exit(env)
    var value: Int64
    try:
        value = outcome^.take()
    except:
        raise Error("scoped service")
    assert_equal(value, Int64(8))
    assert_equal(stats.value().handled, 1)
    assert_equal(stats.value().released, 1)
    assert_true(not stats.value().alive)
    var group = RpcProtocolGroup[Int, Int](1, 2)
    assert_equal(group.unary, 1)
    assert_equal(group.streaming, 2)


# The service scope encloses the server's complete streaming effect, including
# the accepted session's close; opening the producer alone is insufficient.
from effect.rpc.middleware.service import RpcServiceMiddlewareStreamOptions
from effect.rpc.streaming.types import (
    RpcStreamSession,
    RpcStreamEnvironment,
    RpcStreamOperation,
)
from effect.rpc.streaming.handler import RpcStreamHandler
from effect.rpc.streaming.server import RpcStreamServerError
from effect.rpc.definition import OperationId, RpcVersion, RpcCallId
from effect.rpc.wire import (
    RpcEnvelope,
    RpcEnvelopeKind,
    RpcEnvelopePolicy,
    RpcMetadata,
    _freeze,
    _policy,
)
from effect.encoding.frame_parts import FrameParts
from effect.encoding.frame import FramePolicy
from effect.encoding.owned import EncodingBytes
from effect.schema.scalar import json_i64
from effect.schema.json import JsonParser, JsonValue
from effect.schema.context import ParseLimits
from effect.memory.buffer import PreparedValues
from stream_server import (
    Backend,
    Facts,
    Session as BaseSession,
    Open as StreamOpen,
)
from stream_handler import Value, codec, Environment as StreamEnvironment

comptime StreamError = RpcStreamServerError[Value[4], Backend]
comptime StreamCombined = RpcServiceMiddlewareError[Int64, StreamError]


def stream_capacity(error: MemoryError) -> StreamError:
    return StreamError.memory(error)


def stream_combined_capacity(error: MemoryError) -> StreamCombined:
    return .acquire(Int64(error.code))


@fieldwise_init
struct ServiceSession(RpcStreamSession):
    comptime Error = Backend
    var base: BaseSession
    var service: SharedSlot[Stats]

    def send(
        self, var frame: FrameParts
    ) -> Effect[NoneType, Backend, RpcStreamEnvironment]:
        if not self.service.value().alive:
            return self.failed()
        return self.base.send(frame^)

    def receive_frame(
        self,
    ) -> Effect[Optional[EncodingBytes], Backend, RpcStreamEnvironment]:
        if not self.service.value().alive:
            try:
                var construction = EffectConstruction[
                    Backend, RpcStreamEnvironment
                ](self.base.memory.try_clone(), backend_capacity)
                return .from_result_once_with_storage(
                    construction,
                    Outcome[Optional[EncodingBytes], Backend].failure(
                        Backend(-200)
                    ),
                )
            except error:
                return .refused(error^, backend_capacity)
        return self.base.receive_frame()

    def close(self) -> Effect[NoneType, Backend, RpcStreamEnvironment]:
        if not self.service.value().alive:
            return self.failed()
        return self.base.close()

    def failed(self) -> Effect[NoneType, Backend, RpcStreamEnvironment]:
        try:
            var construction = EffectConstruction[
                Backend, RpcStreamEnvironment
            ](self.base.memory.try_clone(), backend_capacity)
            return .from_result_once_with_storage(
                construction, Outcome[NoneType, Backend].failure(Backend(-200))
            )
        except error:
            return .refused(error^, backend_capacity)


def backend_capacity(error: MemoryError) -> Backend:
    return Backend(error.code)


@fieldwise_init
struct StreamConnect(
    Movable,
    def(var SharedSlot[Service], Env) raises MemoryError -> StreamEnvironment,
):
    def __call__(
        self, var service: SharedSlot[Service], env: Env
    ) raises MemoryError -> StreamEnvironment:
        return StreamEnvironment(env.memory().try_clone())


def stream_case() raises:
    var memory = PreparedMemory(4096, 65536)
    var cleanup_memory = PreparedMemory(1024, 65536)
    var plan = MemoryPlan(32 * 1024 * 1024)
    var stats = memory.reserve[Stats]().initialize(Stats(False, 0, 0)).share()
    var source = EffectConstruction[Int64, Env](memory.try_clone(), capacity)
    var selected = EffectConstruction[StreamCombined, Env](
        memory.try_clone(), stream_combined_capacity
    )
    var resources = RpcServiceMiddlewareExecution[Int64, StreamError, Env](
        selected.try_clone(),
        execution[StreamCombined](plan, memory, cleanup_memory),
        source.try_clone(),
        execution[Int64](plan, memory, cleanup_memory),
    )
    var middleware = RpcServiceMiddleware[Service, Int64, Env].from_body(
        Body(source.try_clone(), stats.try_clone()), memory
    )
    var id: OperationId
    var name = _freeze("service-stream".as_bytes(), memory)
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
    var request_payload: JsonValue
    var null_payload: JsonValue
    try:
        var scalar = json_i64(memory)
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
        UInt64(1),
        null_payload^,
        RpcMetadata.empty(memory),
    )
    var incoming = PreparedValues[EncodingBytes](memory, 2)
    var request_frame: FrameParts
    var ack_frame: FrameParts
    try:
        request_frame = request.encode(policy, memory)
        ack_frame = ack.encode(policy, memory)
    except:
        raise Error("frames")
    try:
        incoming.append(request_frame^.into_bytes())
        incoming.append(ack_frame^.into_bytes())
    except:
        raise Error("frame bytes")
    var facts = (
        memory.reserve[Facts]()
        .initialize(
            Facts(
                incoming^, PreparedValues[EncodingBytes](memory, 2), 0, 0, False
            )
        )
        .share()
    )
    var accepted = (
        memory.reserve[ServiceSession]()
        .initialize(
            ServiceSession(
                BaseSession(facts.try_clone(), memory.try_clone()),
                stats.try_clone(),
            )
        )
        .share()
    )
    var handler = RpcStreamHandler[
        Value[1], Value[2], Value[3], Value[4], StreamEnvironment
    ].new(operation^, StreamOpen(facts.try_clone(), memory.try_clone()), memory)
    var server_storage = EffectConstruction[StreamError, StreamEnvironment](
        memory.try_clone(), stream_capacity
    )
    var options = RpcServiceMiddlewareStreamOptions[
        StreamEnvironment, Value[4], ServiceSession
    ](
        server_storage^,
        execution[StreamError](plan, memory, cleanup_memory),
        policy^,
        accepted^,
    )
    var serving = middleware.serve_stream[
        Value[1],
        Value[2],
        Value[3],
        Value[4],
        StreamEnvironment,
        ServiceSession,
        StreamConnect,
    ](resources, StreamConnect(), handler^, options)
    var env = Env(memory.try_clone())
    var result = serving._unsafe_run_exit(env)
    try:
        _ = result^.take()
    except:
        raise Error("service serving lifetime")
    assert_equal(facts.value().pulls, 2)
    assert_equal(facts.value().closes, 1)
    assert_equal(stats.value().released, 1)
    assert_true(not stats.value().alive)


def main() raises:
    inline_case()
    stream_case()
