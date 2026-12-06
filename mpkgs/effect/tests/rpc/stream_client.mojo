"""Injected scoped stream open with distinct move-only payload and error roles."""
from std.atomic import Atomic
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.utils import Variant
from std.testing import assert_equal, assert_true
from effect.rpc.streaming import (
    RpcStreamReader,
    RpcStreamClient,
    RpcStreamOperation,
    RpcStreamError,
    RpcStreamSession,
    RpcStreamConnector,
    RpcStreamEnvironment,
    HasRpcStreamConnector,
    RpcStreamSequence,
    RpcStreamItem,
)
from effect.rpc.definition import (
    OperationId,
    RpcVersion,
    RpcCallId,
    OperationIdError,
    RpcVersionError,
    RpcCallIdError,
)
from effect.rpc.wire import (
    RpcMetadata,
    RpcEnvelopePolicy,
    RpcEnvelope,
    RpcEnvelopeKind,
    RpcWireError,
    _freeze,
)
from effect.encoding.frame import FramePolicy, FrameError
from effect.encoding.frame_parts import FrameParts
from effect.encoding.owned import EncodingBytes
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.core.outcome import Outcome
from effect.core.encoded import EncodedBytes
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.scalar import json_i64
from effect.schema.json import JsonValue
from effect.schema.context import ParseLimits
from effect.schema.issue import SchemaIssue
from effect.scope.shared import SharedScope


@fieldwise_init
struct Value[role: Int](Movable):
    var number: Int64


@fieldwise_init
struct Backend(Movable):
    var code: Int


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
    return BoxedPureCodec[Value[role], JsonValue].new(decode^, encode^, memory)


def backend_memory(error: MemoryError) -> Backend:
    return Backend(error.code)


@fieldwise_init
struct Send(Movable):
    var frame: FrameParts
    var sends: SharedSlot[Atomic[Int]]


def sent(var capture: Send) -> NoneType:
    ref counter = capture.sends._unsafe_mut_pointer()[]
    _ = counter.fetch_add(1)
    return None


def unit(var none: NoneType) -> NoneType:
    return None


@fieldwise_init
struct Replies(Movable):
    var first: Optional[EncodingBytes]
    var second: Optional[EncodingBytes]
    var gate: BlockingSpinLock
    var count: Int


def receive(replies: SharedSlot[Replies]) -> Optional[EncodingBytes]:
    var pointer = replies._unsafe_mut_pointer()
    with BlockingScopedLock(pointer[].gate):
        pointer[].count += 1
        if pointer[].first:
            return pointer[].first.take()
        return pointer[].second.take()


def closed(counter: SharedSlot[Atomic[Int]]) -> NoneType:
    ref value = counter._unsafe_mut_pointer()[]
    _ = value.fetch_add(1)
    return None


@fieldwise_init
struct Session(RpcStreamSession):
    comptime Error = Backend
    var memory: PreparedMemory
    var sends: SharedSlot[Atomic[Int]]
    var replies: SharedSlot[Replies]
    var closes: SharedSlot[Atomic[Int]]

    def send(
        self, var frame: FrameParts
    ) -> Effect[NoneType, Backend, RpcStreamEnvironment]:
        var construction: EffectConstruction[Backend, RpcStreamEnvironment]
        try:
            construction = EffectConstruction[Backend, RpcStreamEnvironment](
                self.memory.try_clone(), backend_memory
            )
        except error:
            return .refused(error^, backend_memory)
        try:
            return Effect[
                NoneType, Backend, RpcStreamEnvironment
            ].sync_once_with_storage[Send, sent](
                construction, Send(frame^, self.sends.try_clone())
            )
        except error:
            return .construction_refused(construction, error^)

    def receive_frame(
        self,
    ) -> Effect[Optional[EncodingBytes], Backend, RpcStreamEnvironment]:
        var construction: EffectConstruction[Backend, RpcStreamEnvironment]
        try:
            construction = EffectConstruction[Backend, RpcStreamEnvironment](
                self.memory.try_clone(), backend_memory
            )
        except error:
            return .refused(error^, backend_memory)
        try:
            return Effect[
                Optional[EncodingBytes], Backend, RpcStreamEnvironment
            ].sync_with_storage[SharedSlot[Replies], receive](
                construction, self.replies.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)

    def close(self) -> Effect[NoneType, Backend, RpcStreamEnvironment]:
        var construction: EffectConstruction[Backend, RpcStreamEnvironment]
        try:
            construction = EffectConstruction[Backend, RpcStreamEnvironment](
                self.memory.try_clone(), backend_memory
            )
        except error:
            return .refused(error^, backend_memory)
        try:
            return Effect[
                NoneType, Backend, RpcStreamEnvironment
            ].sync_with_storage[SharedSlot[Atomic[Int]], closed](
                construction, self.closes.try_clone()
            )
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct Connector(RpcStreamConnector):
    comptime Error = Backend
    comptime Session = Session
    var memory: PreparedMemory
    var session: SharedSlot[Self.Session]

    def open(
        self,
    ) -> Effect[SharedSlot[Self.Session], Backend, RpcStreamEnvironment]:
        var construction: EffectConstruction[Backend, RpcStreamEnvironment]
        try:
            construction = EffectConstruction[Backend, RpcStreamEnvironment](
                self.memory.try_clone(), backend_memory
            )
        except error:
            return .refused(error^, backend_memory)
        try:
            return .from_result_once_with_storage(
                construction,
                Outcome[SharedSlot[Self.Session], Backend].success(
                    self.session.try_clone()
                ),
            )
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct Environment(HasMemory, HasRpcStreamConnector):
    comptime Connector = Connector
    var controls: PreparedMemory
    var connector: Self.Connector

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def rpc_stream_connector(ref self) -> ref[self] Self.Connector:
        return self.connector


comptime ErrorType = RpcStreamError[Value[4], Backend]


def capacity(error: MemoryError) -> ErrorType:
    return .memory(error)


def scenario(
    cancel_first: Bool,
) raises Variant[
    Error,
    MemoryError,
    SchemaIssue,
    OperationIdError,
    RpcVersionError,
    RpcCallIdError,
    FrameError,
    RpcWireError,
]:
    var memory = PreparedMemory(512, 65536)
    var sends = memory.reserve[Atomic[Int]]().initialize(Atomic[Int](0)).share()
    var closes = (
        memory.reserve[Atomic[Int]]().initialize(Atomic[Int](0)).share()
    )
    var policy = RpcEnvelopePolicy(
        FramePolicy(8192), ParseLimits(8192, 16, 128, 16, 64)
    )
    var chunk_payload = json_i64(memory).encode_unconfigured(Int64(11))
    var end_payload = json_i64(memory).encode_unconfigured(Int64(23))
    var chunk = (
        RpcEnvelope(
            OperationId.from_bytes(_freeze("stream".as_bytes(), memory)),
            RpcVersion(1),
            RpcCallId.from_bytes(_freeze("call".as_bytes(), memory)),
            RpcEnvelopeKind.stream_chunk(),
            UInt64(1),
            chunk_payload^,
            RpcMetadata.empty(memory),
        )
        .encode(policy, memory)
        .into_bytes()
    )
    var terminal = (
        RpcEnvelope(
            OperationId.from_bytes(_freeze("stream".as_bytes(), memory)),
            RpcVersion(1),
            RpcCallId.from_bytes(_freeze("call".as_bytes(), memory)),
            RpcEnvelopeKind.stream_end(),
            None,
            end_payload^,
            RpcMetadata.empty(memory),
        )
        .encode(policy, memory)
        .into_bytes()
    )
    var replies = (
        memory.reserve[Replies]()
        .initialize(Replies(chunk^, terminal^, BlockingSpinLock(), 0))
        .share()
    )
    var session = (
        memory.reserve[Session]()
        .initialize(
            Session(
                memory.try_clone(),
                sends.try_clone(),
                replies.try_clone(),
                closes.try_clone(),
            )
        )
        .share()
    )
    var env = Environment(
        memory.try_clone(), Connector(memory.try_clone(), session^)
    )
    var operation = RpcStreamOperation[
        Value[1], Value[2], Value[3], Value[4]
    ].new(
        OperationId.from_bytes(_freeze("stream".as_bytes(), memory)),
        RpcVersion(1),
        codec[1](memory),
        codec[2](memory),
        codec[3](memory),
        codec[4](memory),
        ParseLimits(8192, 16, 128, 16, 64),
    )
    var replaced = operation.with_error_codec[Value[5]](codec[5](memory))
    assert_true(replaced.spec().kind == operation.spec().kind)
    var client = RpcStreamClient[
        Value[1], Value[2], Value[3], Value[4], Backend
    ].new(
        operation^,
        RpcEnvelopePolicy(
            FramePolicy(8192), ParseLimits(8192, 16, 128, 16, 64)
        ),
    )
    var construction = EffectConstruction[ErrorType, Environment](
        memory.try_clone(), capacity
    )
    var scope = SharedScope[ErrorType].prepare(memory, 1)
    var program = client.open(
        construction,
        scope,
        Value[1](7),
        RpcCallId.from_bytes(_freeze("call".as_bytes(), memory)),
        RpcMetadata.empty(memory),
    )
    assert_equal(sends.value().load(), 0)
    var result = program^._unsafe_run_exit(env)
    var reader: RpcStreamReader[Value[2], Value[3], Value[4], Session]
    try:
        reader = result^.take()
    except:
        raise Error("stream open failed")
    assert_equal(reader.call.as_str(), "call")
    assert_true(reader.session.is_open())
    assert_equal(sends.value().load(), 1)
    if cancel_first:
        var cancelled = reader.cancel(construction)._unsafe_run_exit(env)
        try:
            _ = cancelled^.take()
        except:
            raise Error("cancel failed")
        assert_equal(closes.value().load(), 1)
    else:
        var first = reader.next(construction)._unsafe_run_exit(env)
        var chunk: RpcStreamItem[Value[2], Value[3]]
        try:
            chunk = first^.take()
        except:
            raise Error("chunk failed")
        var pair: Tuple[RpcStreamSequence, Value[2]]
        try:
            pair = chunk^.into_chunk()
        except:
            raise Error("expected chunk")
        var (sequence, value) = pair^
        assert_equal(value.number, 11)
        var cloned = reader.try_clone()
        var blocked = cloned.next(construction)._unsafe_run_exit(env)
        assert_true(not blocked.is_success())
        assert_equal(replies.value().count, 1)
        var ack = cloned.acknowledge(sequence, construction)._unsafe_run_exit(
            env
        )
        try:
            _ = ack^.take()
        except:
            raise Error("acknowledgement failed")
        var final = reader.next(construction)._unsafe_run_exit(env)
        var item: RpcStreamItem[Value[2], Value[3]]
        try:
            item = final^.take()
        except:
            raise Error("terminal failed")
        var terminal: Value[3]
        try:
            terminal = item^.into_terminal()
        except:
            raise Error("expected terminal")
        assert_equal(terminal.number, 23)
        assert_equal(replies.value().count, 2)
    var closing = scope.close[Environment, capacity](memory)._unsafe_run_exit(
        env
    )
    try:
        _ = closing^.take()
    except:
        raise Error("scope close failed")
    assert_equal(closes.value().load(), 1)


def main() raises:
    try:
        scenario(False)
        scenario(True)
    except:
        raise Error("stream consumer failed")
