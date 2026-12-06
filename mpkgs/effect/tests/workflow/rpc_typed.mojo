"""Workflow's RPC prerequisite: real registered typed invocation and codecs."""
from std.testing import assert_true, assert_equal
from effect.rpc.typed_operation import RpcOperation
from effect.rpc.typed_handler import RpcHandler, RpcTypedRegistry
from effect.rpc.definition import OperationId, RpcVersion
from effect.workflow.codec import immutable_bytes
from effect.schema.scalar import json_i64
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.json import JsonValue
from effect.schema.context import ParseLimits
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError


@fieldwise_init
struct Env(HasMemory):
    var frames: PreparedMemory
    var calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


struct Errors(FailurePolicy):
    comptime E = Int64

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int64:
        return -1

    def interruption(self) -> Int64:
        return -2

    def defect(self, var reason: Defect) -> Int64:
        return -3

    def provider_failure(self, reason: ProviderFailure) -> Int64:
        return -4

    def finalization(self, var reason: Finalization[Int64]) -> Int64:
        return -5


def memory_error(error: MemoryError) -> Int64:
    return Int64(error.code)


def invoke(request: Int64, mut env: Env) -> Outcome[Int64, Int64]:
    env.calls += 1
    if request < 0:
        return .failure(request)
    return .success(request + 7)


@fieldwise_init
struct Invoke(Movable, def(var Int64) -> Effect[Int64, Int64, Env]):
    var memory: PreparedMemory

    def __call__(self, var request: Int64) -> Effect[Int64, Int64, Env]:
        try:
            var memory = self.memory.try_clone()
            return Effect[Int64, Int64, Env].leaf[Int64, invoke, memory_error](
                request, memory
            )
        except error:
            return .refused(error^, memory_error)


def main() raises:
    var memory = PreparedMemory(512, 32768)
    var name = immutable_bytes("workflow.dispatch".as_bytes(), memory)
    var id: OperationId
    try:
        id = OperationId.from_bytes(name^)
    except:
        raise Error("operation identity failed")
    var version: RpcVersion
    try:
        version = RpcVersion(UInt32(1))
    except:
        raise Error("operation version failed")
    var request = BoxedPureCodec[Int64, JsonValue].from_codec(
        json_i64(memory), memory
    )
    var success = BoxedPureCodec[Int64, JsonValue].from_codec(
        json_i64(memory), memory
    )
    var domain = BoxedPureCodec[Int64, JsonValue].from_codec(
        json_i64(memory), memory
    )
    var operation = RpcOperation[Int64, Int64, Int64].unary(
        id.try_clone(),
        version,
        request^,
        success^,
        domain^,
        ParseLimits(4096, 16, 256, 64, 16),
        memory,
    )
    var handler = RpcHandler[Int64, Int64, Int64, Env].new(
        operation^, Invoke(memory.try_clone()), memory
    )
    var registry = RpcTypedRegistry[Int64, Int64, Int64, Env, 2].prepare(memory)
    var registered = registry.register(handler)
    assert_true(registered.is_success())
    var selected = registry.handler(id, version)
    assert_true(Bool(selected))
    var env = Env(memory.try_clone(), 0)
    var first = selected.value().call(5)
    var result = first.run(env, Errors())
    try:
        assert_equal(result^.take(), Int64(12))
    except:
        raise Error("typed registered invocation failed")
    assert_equal(env.calls, 1)
    var encoded = (
        selected.value().operation().success_codec().encode_ref(Int64(12))
    )
    assert_equal(
        selected.value().operation().success_codec().decode_ref(encoded),
        Int64(12),
    )
    var failed = selected.value().call(-9).run(env, Errors())
    assert_true(not failed.is_success())
    assert_equal(env.calls, 2)
