"""Real heterogeneous unary dispatch and in-process channels; never run in source phase."""
from std.testing import assert_true, assert_equal
from effect.rpc.protocol import RpcProtocol, RpcProtocolError
from effect.rpc.in_process import (
    InProcessRpcChannel,
    InProcessRpcProtocolChannel,
)
from effect.rpc.server import RpcUnaryServer, RpcServerError
from effect.rpc.typed_handler import RpcHandler
from effect.rpc.typed_operation import RpcOperation
from effect.rpc.definition import (
    OperationId,
    RpcCallId,
    RpcVersion,
    RpcOperationKind,
)
from effect.rpc.wire import (
    RpcEnvelopePolicy,
    RpcEnvelope,
    RpcEnvelopeKind,
    RpcMetadata,
    encode_request,
    decode_envelope,
    _freeze,
)
from effect.rpc.registry import RpcRegistryError
from effect.encoding.frame import FramePolicy, complete_frames
from effect.schema.scalar import json_i64, json_bool
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.json import JsonValue
from effect.schema.context import ParseLimits
from effect.core.computation import Effect, EffectConstruction
from effect.core.outcome import Outcome
from effect.memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryError,
    MemoryPlan,
)
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory
    var calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


comptime Protocol = RpcProtocol[Int64, Environment]
comptime ProtocolError = RpcProtocolError[Int64]


def capacity(error: MemoryError) -> ProtocolError:
    return ProtocolError.memory(error)


def domain_capacity(error: MemoryError) -> Int64:
    return Int64(error.code)


def increment(value: Int64, mut env: Environment) -> Outcome[Int64, Int64]:
    env.calls += 1
    return .success(value + 1)


def invert(value: Bool, mut env: Environment) -> Outcome[Bool, Int64]:
    env.calls += 1
    return .success(not value)


@fieldwise_init
struct Increment(Movable, def(var Int64) -> Effect[Int64, Int64, Environment]):
    var memory: PreparedMemory

    def __call__(self, var request: Int64) -> Effect[Int64, Int64, Environment]:
        try:
            var memory = self.memory.try_clone()
            return Effect[Int64, Int64, Environment].leaf[
                Int64, increment, domain_capacity
            ](request, memory)
        except error:
            return .refused(error^, domain_capacity)


@fieldwise_init
struct Invert(Movable, def(var Bool) -> Effect[Bool, Int64, Environment]):
    var memory: PreparedMemory

    def __call__(self, var request: Bool) -> Effect[Bool, Int64, Environment]:
        try:
            var memory = self.memory.try_clone()
            return Effect[Bool, Int64, Environment].leaf[
                Bool, invert, domain_capacity
            ](request, memory)
        except error:
            return .refused(error^, domain_capacity)


def operation_id(
    text: StringSpan, memory: PreparedMemory
) raises -> OperationId:
    var bytes = _freeze(text.as_bytes(), memory)
    try:
        return OperationId.from_bytes(bytes^)
    except:
        raise Error("operation id")


def call_id(memory: PreparedMemory) raises -> RpcCallId:
    var bytes = _freeze("call".as_bytes(), memory)
    try:
        return RpcCallId.from_bytes(bytes^)
    except:
        raise Error("call id")


def main() raises:
    var memory = PreparedMemory(4096, 65536)
    var env = Environment(memory.try_clone(), 0)
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var policy: RpcEnvelopePolicy
    try:
        policy = RpcEnvelopePolicy(FramePolicy(4096), limits)
    except:
        raise Error("policy")
    var number: type_of(json_i64(memory))
    var boolean: type_of(json_bool(memory))
    try:
        number = json_i64(memory)
        boolean = json_bool(memory)
    except:
        raise Error("scalar")
    var version: RpcVersion
    try:
        version = RpcVersion(1)
    except:
        raise Error("version")
    var first = RpcOperation[Int64, Int64, Int64].unary(
        operation_id("increment", memory),
        version,
        BoxedPureCodec[Int64, JsonValue].from_codec(number.try_clone(), memory),
        BoxedPureCodec[Int64, JsonValue].from_codec(number.try_clone(), memory),
        BoxedPureCodec[Int64, JsonValue].from_codec(number.try_clone(), memory),
        limits,
        memory,
    )
    var second = RpcOperation[Bool, Bool, Int64].unary(
        operation_id("invert", memory),
        version,
        BoxedPureCodec[Bool, JsonValue].from_codec(boolean.try_clone(), memory),
        BoxedPureCodec[Bool, JsonValue].from_codec(boolean.try_clone(), memory),
        BoxedPureCodec[Int64, JsonValue].from_codec(number.try_clone(), memory),
        limits,
        memory,
    )
    var protocol = Protocol.new(policy, memory)
    var registration = protocol.register(
        RpcHandler[Int64, Int64, Int64, Environment].new(
            first.try_clone(), Increment(memory.try_clone()), memory
        )
    )
    try:
        _ = registration^.take()
    except:
        raise Error("registration")
    var second_registration = protocol.register(
        RpcHandler[Bool, Bool, Int64, Environment].new(
            second.try_clone(), Invert(memory.try_clone()), memory
        )
    )
    try:
        _ = second_registration^.take()
    except:
        raise Error("registration")
    var duplicate = protocol.register(
        RpcHandler[Int64, Int64, Int64, Environment].new(
            first.try_clone(), Increment(memory.try_clone()), memory
        )
    )
    var rejected = False
    try:
        _ = duplicate^.take()
    except error:
        rejected = error.kind == RpcRegistryError.DuplicateOperation
    assert_true(rejected)
    var conflicting = first.try_clone()
    conflicting._spec.kind = RpcOperationKind.Stream
    var conflict = protocol.register(
        RpcHandler[Int64, Int64, Int64, Environment].new(
            conflicting^, Increment(memory.try_clone()), memory
        )
    )
    rejected = False
    try:
        _ = conflict^.take()
    except error:
        rejected = error.kind == RpcRegistryError.OperationKindConflict
    assert_true(rejected)
    var construction = EffectConstruction[ProtocolError, Environment](
        memory.try_clone(), capacity
    )
    for index in range(2):
        var payload: JsonValue
        try:
            payload = number.encode_ref(
                Int64(4)
            ) if index == 0 else boolean.encode_ref(True)
        except:
            raise Error("payload")
        var call = call_id(memory)
        var request: type_of(
            encode_request(first.spec(), call, payload, policy, memory)
        )
        try:
            if index == 0:
                request = encode_request(
                    first.spec(), call, payload, policy, memory
                )
            else:
                request = encode_request(
                    second.spec(), call, payload, policy, memory
                )
        except:
            raise Error("request")
        var recipe = protocol.handle(construction, request^)
        assert_equal(env.calls, index)
        var result = recipe._unsafe_run_exit(env)
        var response: type_of(result^.take())
        try:
            response = result^.take()
        except:
            raise Error("protocol")
        var frames: type_of(complete_frames(response.as_span(), policy.frame))
        try:
            frames = complete_frames(response.as_span(), policy.frame)
        except:
            raise Error("frames")
        var envelope: type_of(decode_envelope(frames.payload, policy, memory))
        try:
            envelope = decode_envelope(frames.payload, policy, memory)
        except:
            raise Error("reply")
        assert_true(envelope.kind.is_success())
        if index == 0:
            try:
                assert_equal(number.decode_ref(envelope.payload), Int64(5))
            except:
                raise Error("number reply")
        else:
            try:
                assert_true(not boolean.decode_ref(envelope.payload))
            except:
                raise Error("bool reply")
    var unknown = RpcEnvelope(
        operation_id("unknown", memory),
        version,
        call_id(memory),
        RpcEnvelopeKind.request(),
        None,
        number.encode_ref(Int64(0)),
        RpcMetadata.empty(memory),
    )
    var unknown_frame: type_of(unknown.encode(policy, memory))
    try:
        unknown_frame = unknown.encode(policy, memory)
    except:
        raise Error("unknown frame")
    var channel = InProcessRpcProtocolChannel[Int64, Environment].new(
        protocol.try_clone(memory)
    )
    var unknown_program = channel.exchange[Environment](unknown_frame^, memory)
    var unknown_exit = unknown_program._unsafe_run_exit(env)
    rejected = False
    try:
        _ = unknown_exit^.take()
    except reason:
        try:
            rejected = reason^.take_expected().kind() == 2
        except:
            raise Error("unknown expected")
    assert_true(rejected)
    var server = RpcUnaryServer[Int64, Int64, Int64, Environment].new(
        RpcHandler[Int64, Int64, Int64, Environment].new(
            first.try_clone(), Increment(memory.try_clone()), memory
        ),
        policy.copy(),
    )
    var plain = InProcessRpcChannel[Int64, Int64, Int64, Environment].new(
        server.try_clone()
    )
    comptime ServerError = RpcServerError[Int64]
    var server_construction = EffectConstruction[ServerError, Environment](
        memory.try_clone(), ServerError.memory
    )
    var plan = MemoryPlan(8 * 1024 * 1024)
    var cleanup = PreparedCleanupConfig[ServerError].new(
        PreparedCleanupPool[ServerError].prepare(plan, 8, 8), memory.try_clone()
    )
    var direct = InProcessRpcChannel[
        Int64, Int64, Int64, Environment
    ].new_with_storage(
        server^, server_construction, server_construction, cleanup
    )

    var call = call_id(memory)
    var request_envelope = RpcEnvelope(
        first.spec().id.try_clone(),
        version,
        call^,
        RpcEnvelopeKind.request(),
        None,
        number.encode_ref(Int64(8)),
        RpcMetadata.empty(memory),
    )
    var direct_frame: type_of(request_envelope.encode(policy, memory))
    try:
        direct_frame = request_envelope.encode(policy, memory)
    except:
        raise Error("direct frame")
    var direct_program = direct.exchange[Environment](direct_frame^, memory)
    var direct_exit = direct_program._unsafe_run_exit(env)
    try:
        _ = direct_exit^.take()
    except:
        raise Error("direct channel")
    assert_equal(env.calls, 3)
    # Recognized identity reaches the real server kind check, not UnknownOperation.
    var wrong = RpcEnvelope(
        first.spec().id.try_clone(),
        version,
        call_id(memory),
        RpcEnvelopeKind.success(),
        None,
        number.encode_ref(Int64(1)),
        RpcMetadata.empty(memory),
    )
    var wrong_frame: type_of(wrong.encode(policy, memory))
    try:
        wrong_frame = wrong.encode(policy, memory)
    except:
        raise Error("wrong-kind frame")
    var wrong_program = channel.exchange[Environment](wrong_frame^, memory)
    var wrong_exit = wrong_program._unsafe_run_exit(env)
    rejected = False
    try:
        _ = wrong_exit^.take()
    except reason:
        try:
            rejected = reason^.take_expected().kind() == 1
        except:
            raise Error("server expected")
    assert_true(rejected)
    assert_equal(env.calls, 3)
