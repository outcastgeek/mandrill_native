"""Move-only streaming producer/handler contracts; compile without execution."""
from std.testing import assert_equal, assert_true
from effect.rpc.streaming.producer import RpcProduced, RpcStreamProducer
from effect.rpc.streaming.handler import RpcStreamContext, RpcStreamHandler
from effect.rpc.streaming.types import RpcStreamOperation
from effect.rpc.definition import OperationId, RpcVersion, RpcCallId
from effect.rpc.wire import RpcMetadata, _freeze
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.scalar import json_i64
from effect.schema.json import JsonValue
from effect.schema.context import ParseLimits
from effect.schema.issue import SchemaIssue
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.core.outcome import Outcome, Defect
from effect.memory.storage import PreparedMemory, MemoryError
from effect.memory.buffer import PreparedValues


@fieldwise_init
struct Value[role: Int](Movable):
    var number: Int64


@fieldwise_init
struct Decode[role: Int](
    Movable, def(JsonValue) -> Outcome[Value[role], SchemaIssue]
):
    var memory: PreparedMemory

    def __call__(
        self, value: JsonValue
    ) -> Outcome[Value[Self.role], SchemaIssue]:
        try:
            var scalar = json_i64(self.memory)
            return .success(Value[Self.role](scalar.decode_unconfigured(value)))
        except error:
            return .failure(error^)


@fieldwise_init
struct Encode[role: Int](
    Movable, def(Value[role]) -> Outcome[JsonValue, SchemaIssue]
):
    var memory: PreparedMemory

    def __call__(
        self, value: Value[Self.role]
    ) -> Outcome[JsonValue, SchemaIssue]:
        try:
            var scalar = json_i64(self.memory)
            return .success(scalar.encode_unconfigured(value.number))
        except error:
            return .failure(error^)


def codec[
    role: Int
](memory: PreparedMemory) raises SchemaIssue -> BoxedPureCodec[
    Value[role], JsonValue
]:
    var decode: Decode[role]
    var encode: Encode[role]
    try:
        decode = Decode[role](memory.try_clone())
        encode = Encode[role](memory.try_clone())
    except error:
        raise SchemaIssue.backing(error)
    return .new(decode^, encode^, memory)


@fieldwise_init
struct Environment(HasMemory, Movable):
    var controls: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls


@fieldwise_init
struct Outer(HasMemory, Movable):
    var controls: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls


def capacity(error: MemoryError) -> Value[4]:
    return Value[4](Int64(error.code))


@fieldwise_init
struct Project(Movable, def(Outer) raises MemoryError -> Environment):
    def __call__(self, outer: Outer) raises MemoryError -> Environment:
        return Environment(outer.controls.try_clone())


comptime Producer = RpcStreamProducer[Value[2], Value[3], Value[4], Environment]


@fieldwise_init
struct Open(
    Movable,
    def(
        var Value[1], var RpcStreamContext
    ) -> Effect[Producer, Value[4], Environment],
):
    var construction: EffectConstruction[Value[4], Environment]

    def __call__(
        self, var request: Value[1], var context: RpcStreamContext
    ) -> Effect[Producer, Value[4], Environment]:
        if request.number < 0:
            return .from_result_once_with_storage(
                self.construction,
                Outcome[Producer, Value[4]].failure(Value[4](-request.number)),
            )
        try:
            var chunks = PreparedValues[Value[2]](self.construction.memory(), 1)
            chunks.append(Value[2](request.number))
            var producer = Producer.finite(
                chunks^, Value[3](99), Defect(812), self.construction
            )
            return .from_result_once_with_storage(
                self.construction,
                Outcome[Producer, Value[4]].success(producer^),
            )
        except error:
            return .construction_refused(self.construction, error^)


def main() raises:
    var memory = PreparedMemory(2048, 65536)
    var environment = Environment(memory.try_clone())
    var construction = EffectConstruction[Value[4], Environment](
        memory.try_clone(), capacity
    )
    var id: OperationId
    var version: RpcVersion
    var operation_bytes = _freeze("stream".as_bytes(), memory)
    try:
        id = OperationId.from_bytes(operation_bytes^)
    except:
        raise Error("operation")
    try:
        version = RpcVersion(1)
    except:
        raise Error("version")
    var operation = RpcStreamOperation[
        Value[1], Value[2], Value[3], Value[4]
    ].new(
        id^,
        version,
        codec[1](memory),
        codec[2](memory),
        codec[3](memory),
        codec[4](memory),
        ParseLimits(8192, 16, 128, 16, 64),
    )
    var handler = RpcStreamHandler[
        Value[1], Value[2], Value[3], Value[4], Environment
    ].new(operation^, Open(construction.try_clone()), memory)
    var retained = handler.try_clone()
    var call: RpcCallId
    var call_bytes = _freeze("call".as_bytes(), memory)
    try:
        call = RpcCallId.from_bytes(call_bytes^)
    except:
        raise Error("call")
    var opened = handler.call(
        Value[1](7),
        RpcStreamContext(call.try_clone(), RpcMetadata.empty(memory)),
    )
    var result = opened._unsafe_run_exit(environment)
    var producer: Producer
    try:
        producer = result^.take()
    except:
        raise Error("open")
    var alias = producer.try_clone()
    var pull = producer.pull()
    var chunk = pull._unsafe_run_exit(environment)
    var produced: RpcProduced[Value[2], Value[3]]
    try:
        produced = chunk^.take()
    except:
        raise Error("chunk")
    assert_true(produced.is_chunk())
    var item = produced^.take_chunk()
    assert_equal(item.take().number, 7)
    var terminal = pull._unsafe_run_exit(environment)
    try:
        produced = terminal^.take()
    except:
        raise Error("terminal")
    var end = produced^.take_terminal()
    assert_equal(end.take().number, 99)
    var exhausted = alias.pull()._unsafe_run_exit(environment)
    var exhausted_code = 0
    try:
        _ = exhausted^.take()
    except reason:
        try:
            exhausted_code = reason^.take_defect().code
        except:
            raise Error("exhausted cause")
    assert_equal(exhausted_code, 812)
    var outer = Outer(memory.try_clone())
    var selected = EffectConstruction[Value[4], Outer](
        memory.try_clone(), capacity
    )
    var provided = retained^.provide_some[Outer, Project](selected, Project())
    var outer_open = provided.call(
        Value[1](8), RpcStreamContext(call^, RpcMetadata.empty(memory))
    )
    var outer_result = outer_open._unsafe_run_exit(outer)
    var outer_producer: RpcStreamProducer[Value[2], Value[3], Value[4], Outer]
    try:
        outer_producer = outer_result^.take()
    except:
        raise Error("provided open")
    var outer_chunk = outer_producer.pull()._unsafe_run_exit(outer)
    assert_true(outer_chunk.is_success())
