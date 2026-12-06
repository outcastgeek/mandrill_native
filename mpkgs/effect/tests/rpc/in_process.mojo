"""Distinct caller/server environments through the actual encoded server route."""
from std.testing import assert_equal
from effect.rpc.in_process import (
    InProcessRpcChannel,
    InProcessRpcProtocolChannel,
)
from effect.rpc.protocol import RpcProtocol, RpcProtocolError
from effect.rpc.server import RpcUnaryServer, RpcServerError
from effect.rpc.typed_handler import RpcHandler
from effect.rpc.typed_operation import RpcOperation
from effect.rpc.wire import (
    RpcEnvelope,
    RpcEnvelopeKind,
    RpcEnvelopePolicy,
    RpcMetadata,
    decode_envelope,
)
from effect.rpc.definition import RpcVersion
from effect.encoding.frame import FramePolicy, complete_frames
from effect.schema.scalar import json_i64
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.json import JsonValue
from effect.schema.context import ParseLimits
from effect.core.computation import EffectConstruction
from effect.core.shared_environment import SharedEnvironment
from effect.memory.storage import HasMemory, PreparedMemory, MemoryPlan
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from protocol import Environment, Increment, operation_id, call_id


@fieldwise_init
struct Caller(HasMemory):
    var controls: PreparedMemory
    var marker: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls


def main() raises:
    var memory = PreparedMemory(4096, 65536)
    var caller = Caller(memory.try_clone(), 27)
    var shared: SharedEnvironment[Environment]
    try:
        shared = SharedEnvironment[Environment].new(
            Environment(memory.try_clone(), 0), memory
        )
    except:
        raise Error("shared environment")
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var policy: RpcEnvelopePolicy
    var version: RpcVersion
    try:
        policy = RpcEnvelopePolicy(FramePolicy(4096), limits)
    except:
        raise Error("frame policy")
    try:
        version = RpcVersion(1)
    except:
        raise Error("policy")
    var scalar: type_of(json_i64(memory))
    try:
        scalar = json_i64(memory)
    except:
        raise Error("scalar")
    var operation = RpcOperation[Int64, Int64, Int64].unary(
        operation_id("shared", memory),
        version,
        BoxedPureCodec[Int64, JsonValue].from_codec(scalar.try_clone(), memory),
        BoxedPureCodec[Int64, JsonValue].from_codec(scalar.try_clone(), memory),
        BoxedPureCodec[Int64, JsonValue].from_codec(scalar.try_clone(), memory),
        limits,
        memory,
    )
    var handler = RpcHandler[Int64, Int64, Int64, Environment].new(
        operation.try_clone(), Increment(memory.try_clone()), memory
    )
    var server = RpcUnaryServer[Int64, Int64, Int64, Environment].new(
        handler^, policy.copy()
    )
    comptime ErrorType = RpcServerError[Int64]
    var construction = EffectConstruction[ErrorType, Environment](
        memory.try_clone(), ErrorType.memory
    )
    var plan = MemoryPlan(8 * 1024 * 1024)
    var cleanup = PreparedCleanupConfig[ErrorType].new(
        PreparedCleanupPool[ErrorType].prepare(plan, 8, 8), memory.try_clone()
    )
    var ordinary = InProcessRpcChannel[Int64, Int64, Int64, Environment].new(
        server.try_clone(), shared.try_clone()
    )
    var stored = InProcessRpcChannel[
        Int64, Int64, Int64, Environment
    ].new_with_storage(
        server^, shared.try_clone(), construction, construction, cleanup
    )
    for index in range(2):
        var request = RpcEnvelope(
            operation.spec().id.try_clone(),
            version,
            call_id(memory),
            RpcEnvelopeKind.request(),
            None,
            scalar.encode_ref(Int64(4)),
            RpcMetadata.empty(memory),
        )
        var frame: type_of(request.encode(policy, memory))
        try:
            frame = request.encode(policy, memory)
        except:
            raise Error("frame")
        var program: type_of(ordinary.exchange[Caller](frame^, memory))
        if index == 0:
            program = ordinary.exchange[Caller](frame^, memory)
        else:
            program = stored.exchange[Caller](frame^, memory)
        assert_equal(shared._state.value().environment.calls, index)
        var outcome = program._unsafe_run_exit(caller)
        var bytes: type_of(outcome^.take())
        try:
            bytes = outcome^.take()
        except:
            raise Error("channel")
        var frames: type_of(complete_frames(bytes.as_span(), policy.frame))
        try:
            frames = complete_frames(bytes.as_span(), policy.frame)
        except:
            raise Error("reply frame")
        var reply: type_of(decode_envelope(frames.payload, policy, memory))
        try:
            reply = decode_envelope(frames.payload, policy, memory)
        except:
            raise Error("reply")
        try:
            assert_equal(scalar.decode_ref(reply.payload), Int64(5))
        except:
            raise Error("payload")
    var protocol = RpcProtocol[Int64, Environment].new(policy, memory)
    var registered = protocol.register(
        RpcHandler[Int64, Int64, Int64, Environment].new(
            operation.try_clone(), Increment(memory.try_clone()), memory
        )
    )
    try:
        _ = registered^.take()
    except:
        raise Error("registration")
    var channel = InProcessRpcProtocolChannel[Int64, Environment].new(
        protocol^, shared.try_clone()
    )
    var request = RpcEnvelope(
        operation.spec().id.try_clone(),
        version,
        call_id(memory),
        RpcEnvelopeKind.request(),
        None,
        scalar.encode_ref(Int64(6)),
        RpcMetadata.empty(memory),
    )
    var frame: type_of(request.encode(policy, memory))
    try:
        frame = request.encode(policy, memory)
    except:
        raise Error("protocol frame")
    var program = channel.exchange[Caller](frame^, memory)
    var outcome = program._unsafe_run_exit(caller)
    try:
        _ = outcome^.take()
    except:
        raise Error("protocol channel")
    assert_equal(shared._state.value().environment.calls, 3)
    assert_equal(caller.marker, 27)
