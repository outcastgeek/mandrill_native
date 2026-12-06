"""The admitted native server decodes, invokes and encodes the canonical exchange."""
from std.atomic import Atomic
from std.testing import assert_true, assert_equal
from effect.rpc.prepared.client import (
    PreparedRpcPayloadCodec,
    PreparedRpcOperation,
    PreparedRpcClient,
    PreparedRpcClientError,
)
from effect.rpc.prepared.memory import PreparedRpcCapacity, PreparedRpcMemory
from effect.rpc.prepared.wire import (
    PreparedRpcWire,
    PreparedRpcMetadataEntry,
    PreparedRpcEnvelope,
)
from effect.rpc.prepared.in_process import (
    PreparedRpcHandler,
    PreparedInProcessRpcChannel,
    PreparedRpcServerError,
)
from effect.rpc.definition import (
    OperationId,
    RpcCallId,
    RpcVersion,
    RpcOperationSpec,
    RpcOperationKind,
)
from effect.rpc.wire import RpcEnvelopePolicy, _freeze
from effect.schema.writer import PreparedJsonWriterPool
from effect.schema.prepared_writer import PreparedJsonWriterCapacity
from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
    PreparedJsonValue,
)
from effect.schema.validation_pool import (
    PreparedJsonValidationPool,
    PreparedJsonValidationCapacity,
)
from effect.schema.owned_writer import JsonWriter
from effect.schema.issue import SchemaIssue
from effect.schema.context import ParseLimits
from effect.encoding.frame import FramePolicy
from effect.core.computation import HasMemory, EffectConstruction
from effect.core.outcome import Outcome, Defect, LibraryDefect
from effect.runtime.poll import PendingOperation, RunContext
from effect.memory.storage import PreparedMemory, MemoryPlan, SharedSlot
from effect.memory.buffer import PreparedValues


struct Codec(PreparedRpcPayloadCodec):
    comptime Request = Bool
    comptime Success = Bool
    comptime DomainError = Bool

    def __init__(out self):
        pass

    def write_request(self, value: Bool, mut to: JsonWriter) raises SchemaIssue:
        to.boolean(value)

    def read_request[
        origin: ImmOrigin
    ](self, from_: PreparedJsonValue[origin]) raises SchemaIssue -> Bool:
        return from_.as_bool()

    def write_success(self, value: Bool, mut to: JsonWriter) raises SchemaIssue:
        to.boolean(value)

    def read_success[
        origin: ImmOrigin
    ](self, from_: PreparedJsonValue[origin]) raises SchemaIssue -> Bool:
        return from_.as_bool()

    def write_error(self, value: Bool, mut to: JsonWriter) raises SchemaIssue:
        to.boolean(value)

    def read_error[
        origin: ImmOrigin
    ](self, from_: PreparedJsonValue[origin]) raises SchemaIssue -> Bool:
        return from_.as_bool()


@fieldwise_init
struct Native(PendingOperation):
    comptime A = Outcome[Bool, Bool]
    comptime E = Defect
    var value: Bool
    var done: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        self.done = True
        if self.value:
            return Outcome[Self.A, Self.E].success(Self.A.success(True))
        return Outcome[Self.A, Self.E].success(Self.A.failure(False))

    def cancelled(self) -> Defect:
        return Defect.library(LibraryDefect.RunDriverDropped)

    def driver_lost(self) -> Defect:
        return self.cancelled()


@fieldwise_init
struct Handler(PreparedRpcHandler):
    comptime Request = Bool
    comptime Success = Bool
    comptime DomainError = Bool
    comptime Operation = Native
    var calls: SharedSlot[Atomic[Int]]

    def handle(
        self, var request: Bool, envelope: PreparedRpcEnvelope
    ) -> Native:
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(1)
        return Native(request and len(envelope.metadata()) == 1, False)


@fieldwise_init
struct Env(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def main() raises:
    var wc = PreparedJsonWriterCapacity(16, 4096, 1024, 32, 16, 16, 16)
    var pc = PreparedJsonParserCapacity(128, 4096, 16, 8)
    var vc = PreparedJsonValidationCapacity(4, 16)
    var capacity = PreparedRpcCapacity(1, 4105, 4105)
    var schema_bytes = (
        wc.storage_bytes()
        + pc.storage_bytes()
        + vc.storage_bytes()
        + PreparedMemory.storage_bytes(0, 0)
    )
    var exchange_bytes = (
        capacity.storage_bytes() + PreparedMemory.storage_bytes(0, 0)
    )
    var controls = PreparedMemory(512, max(schema_bytes, exchange_bytes))
    var plan = MemoryPlan(schema_bytes, backing=controls)
    var writers = PreparedJsonWriterPool.prepare(plan, wc, controls)
    var parser = PreparedJsonParserPool.prepare(plan, pc, controls, writers)
    var validation = PreparedJsonValidationPool.prepare(plan, vc, writers)
    var wire = PreparedRpcWire.new(writers^, parser^, validation^)
    var exchange_plan = MemoryPlan(exchange_bytes, backing=controls)
    var memory = PreparedRpcMemory.prepare(exchange_plan, capacity)
    var name = _freeze("prepared.in-process".as_bytes(), controls)
    var id: OperationId
    try:
        id = OperationId.from_bytes(name^)
    except:
        raise Error("operation")
    var call_name = _freeze("native-call".as_bytes(), controls)
    var call: RpcCallId
    try:
        call = RpcCallId.from_bytes(call_name^)
    except:
        raise Error("call")
    var version: RpcVersion
    try:
        version = RpcVersion(UInt32(1))
    except:
        raise Error("version")
    var frame: FramePolicy
    try:
        frame = FramePolicy(4096)
    except:
        raise Error("frame")
    var policy = RpcEnvelopePolicy(frame^, ParseLimits(4096, 16, 128, 64, 16))
    var operation = PreparedRpcOperation[Codec].new(
        RpcOperationSpec(id^, version, RpcOperationKind.Unary),
        policy.json,
        Codec(),
    )
    var owner = (
        controls.reserve[PreparedRpcOperation[Codec]]()
        .initialize(operation^)
        .share()
    )
    var calls = controls.reserve[Atomic[Int]]().initialize(Atomic(0)).share()
    var handler = (
        controls.reserve[Handler]()
        .initialize(Handler(calls.try_clone()))
        .share()
    )
    comptime Channel = PreparedInProcessRpcChannel[Codec, Handler]
    var provider = Channel.new(
        owner.try_clone(), handler^, policy, wire.try_clone()
    )
    var channel = controls.reserve[Channel]().initialize(provider^).share()
    var client = PreparedRpcClient[Codec].new(owner^, policy, wire^, memory^)
    comptime ErrorType = PreparedRpcClientError[Bool, PreparedRpcServerError]
    var construction = EffectConstruction[ErrorType, Env](
        controls.try_clone(), ErrorType.memory
    )
    var pairs = PreparedValues[PreparedRpcMetadataEntry](controls, 1)
    pairs.append(
        PreparedRpcMetadataEntry(
            _freeze("trace".as_bytes(), controls),
            _freeze("one".as_bytes(), controls),
        )
    )
    var request = controls.reserve[Bool]().initialize(True).share()
    var metadata = (
        controls.reserve[PreparedValues[PreparedRpcMetadataEntry]]()
        .initialize(pairs^)
        .share()
    )
    var program = client.call[Env, Channel](
        construction, channel, request, call, metadata
    )
    assert_equal(calls.value().load(), 0)
    var env = Env(controls.try_clone())
    var result = program._unsafe_run_exit(env)
    var success: Bool
    try:
        success = result^.take()
    except:
        raise Error("prepared native success")
    assert_true(success)
    assert_equal(calls.value().load(), 1)
    var error_pairs = PreparedValues[PreparedRpcMetadataEntry](controls, 1)
    error_pairs.append(
        PreparedRpcMetadataEntry(
            _freeze("trace".as_bytes(), controls),
            _freeze("two".as_bytes(), controls),
        )
    )
    var error_request = controls.reserve[Bool]().initialize(False).share()
    var error_metadata = (
        controls.reserve[PreparedValues[PreparedRpcMetadataEntry]]()
        .initialize(error_pairs^)
        .share()
    )
    var failed = client.call[Env, Channel](
        construction, channel, error_request, call, error_metadata
    )
    var terminal = failed._unsafe_run_exit(env)
    assert_true(not terminal.is_success())
    assert_equal(calls.value().load(), 2)
