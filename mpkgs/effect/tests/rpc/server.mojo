"""Unary request/domain/success frames and affine server recipes; compile only."""
from std.testing import assert_equal, assert_true
from effect.rpc.server import RpcUnaryServer, RpcServerError
from effect.rpc.typed_handler import RpcHandler
from effect.rpc.typed_operation import RpcOperation
from effect.rpc.definition import OperationId, RpcCallId, RpcVersion
from effect.rpc.wire import (
    RpcEnvelopePolicy,
    RpcMetadata,
    encode_request,
    decode_envelope,
    _freeze,
)
from effect.encoding.frame import FramePolicy, complete_frames
from effect.schema.scalar import json_i64
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.json import JsonValue
from effect.schema.context import ParseLimits
from effect.core.computation import Effect, EffectConstruction
from effect.core.outcome import Outcome
from effect.memory.storage import HasMemory, PreparedMemory, MemoryError
from effect.memory.cleanup import (
    PreparedCleanupPool,
    PreparedCleanupConfig,
    PreparedExitMapper,
)
from effect.memory.storage import MemoryPlan


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory
    var calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


comptime Server = RpcUnaryServer[Int64, Int64, Int64, Environment]
comptime ServerError = RpcServerError[Int64]


def capacity(error: MemoryError) -> ServerError:
    return ServerError.memory(error)


def domain_capacity(error: MemoryError) -> Int64:
    return Int64(error.code)


def invoke(value: Int64, mut env: Environment) -> Outcome[Int64, Int64]:
    env.calls += 1
    if value < 0:
        return .failure(-value)
    return .success(value + 1)


@fieldwise_init
struct Handler(Movable, def(var Int64) -> Effect[Int64, Int64, Environment]):
    var memory: PreparedMemory
    var depleted: PreparedMemory

    def __call__(self, var request: Int64) -> Effect[Int64, Int64, Environment]:
        var storage: PreparedMemory
        try:
            storage = (
                self.depleted.try_clone() if request
                == 99 else self.memory.try_clone()
            )
        except error:
            return .refused(error^, domain_capacity)
        return Effect[Int64, Int64, Environment].leaf[
            Int64, invoke, domain_capacity
        ](request, storage)


def main() raises:
    var memory = PreparedMemory(2048, 65536)
    var environment = Environment(memory.try_clone(), 0)
    var name = _freeze("rpc.echo".as_bytes(), memory)
    var id: OperationId
    try:
        id = OperationId.from_bytes(name^)
    except:
        raise Error("id")
    var version: RpcVersion
    try:
        version = RpcVersion(1)
    except:
        raise Error("version")
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var scalar: type_of(json_i64(memory))
    try:
        scalar = json_i64(memory)
    except:
        raise Error("scalar")
    var operation = RpcOperation[Int64, Int64, Int64].unary(
        id^,
        version,
        BoxedPureCodec[Int64, JsonValue].from_codec(scalar.try_clone(), memory),
        BoxedPureCodec[Int64, JsonValue].from_codec(scalar.try_clone(), memory),
        BoxedPureCodec[Int64, JsonValue].from_codec(scalar.try_clone(), memory),
        limits,
        memory,
    )
    var frame: FramePolicy
    try:
        frame = FramePolicy(4096)
    except:
        raise Error("policy")
    var policy = RpcEnvelopePolicy(frame^, limits)
    var handler = RpcHandler[Int64, Int64, Int64, Environment].new(
        operation.try_clone(),
        Handler(memory.try_clone(), PreparedMemory(0, 65536)),
        memory,
    )
    var server = Server.new(handler^, policy.copy())
    var construction = EffectConstruction[ServerError, Environment](
        memory.try_clone(), capacity
    )
    var plan = MemoryPlan(8 * 1024 * 1024)
    var cleanup = PreparedCleanupConfig[ServerError].new(
        PreparedCleanupPool[ServerError].prepare(plan, 1, 8), memory.try_clone()
    )
    for number in range(4):
        var call: RpcCallId
        var call_bytes = _freeze("call".as_bytes(), memory)
        try:
            call = RpcCallId.from_bytes(call_bytes^)
        except:
            raise Error("call")
        var payload: type_of(scalar.encode_ref(Int64(4)))
        try:
            payload = scalar.encode_ref(
                Int64(99) if number
                == 3 else Int64(-7) if number
                == 1 else Int64(4)
            )
        except:
            raise Error("payload")
        var request: type_of(
            encode_request(operation.spec(), call, payload, policy, memory)
        )
        try:
            request = encode_request(
                operation.spec(), call, payload, policy, memory
            )
        except:
            raise Error("frame")
        var recipe: Effect[
            type_of(server.handle(construction, request.try_clone())).A,
            ServerError,
            Environment,
        ]
        if number >= 2:
            recipe = server.handle_with_storage(construction, cleanup, request^)
        else:
            recipe = server.handle(construction, request^)
        assert_equal(environment.calls, number)
        if number == 2:
            # Real selected cleanup capacity is held by another legitimate
            # admitted mapper. Refusal must leave this recipe's bytes unclaimed.
            var held = PreparedExitMapper[ServerError].admit(cleanup, memory)
            var blocked = recipe._unsafe_run_exit(environment)
            var refused = False
            try:
                _ = blocked^.take()
            except reason:
                try:
                    refused = reason^.take_expected().is_memory()
                except:
                    raise Error("prepared capacity reason")
            assert_true(refused)
            assert_equal(environment.calls, number)
            _ = held^
        var exit = recipe._unsafe_run_exit(environment)
        var parts: type_of(exit^.take())
        try:
            parts = exit^.take()
        except:
            raise Error("server")
        var bytes: type_of(parts^.into_bytes())
        try:
            bytes = parts^.into_bytes()
        except:
            raise Error("reply bytes")
        var frames: type_of(complete_frames(bytes.as_slice(), policy.frame))
        try:
            frames = complete_frames(bytes.as_slice(), policy.frame)
        except:
            raise Error("reply frames")
        var reply: type_of(decode_envelope(frames.payload, policy, memory))
        try:
            reply = decode_envelope(frames.payload, policy, memory)
        except:
            raise Error("reply envelope")
        assert_true(reply.call == call)
        assert_true(
            reply.kind.is_domain_error() if number == 1
            or number == 3 else reply.kind.is_success()
        )
        var output: Int64
        try:
            output = scalar.decode_ref(reply.payload)
        except:
            raise Error("reply payload")
        assert_equal(
            output,
            Int64(MemoryError.NoSlot) if number
            == 3 else Int64(7) if number
            == 1 else Int64(5),
        )
        var replay = recipe._unsafe_run_exit(environment)
        var consumed = False
        try:
            _ = replay^.take()
        except reason:
            try:
                consumed = reason^.take_expected().is_input_consumed()
            except:
                raise Error("expected consumed")
        assert_true(consumed)
    assert_equal(environment.calls, 3)
