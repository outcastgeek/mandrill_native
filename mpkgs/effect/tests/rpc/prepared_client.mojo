"""An injectable native channel returns the same admitted exchange to the client."""
from std.atomic import Atomic
from std.testing import assert_true, assert_equal
from effect.rpc.prepared.client import (
    PreparedRpcPayloadCodec,
    PreparedRpcOperation,
    PreparedRpcChannel,
    PreparedRpcClient,
    PreparedRpcClientError,
)
from effect.rpc.prepared.memory import (
    PreparedRpcCapacity,
    PreparedRpcMemory,
    PreparedRpcExchange,
)
from effect.rpc.prepared.wire import PreparedRpcWire, PreparedRpcMetadataEntry
from effect.rpc.definition import (
    OperationId,
    RpcCallId,
    RpcVersion,
    RpcOperationSpec,
    RpcOperationKind,
)
from effect.rpc.wire import (
    RpcEnvelope,
    RpcEnvelopeKind,
    RpcEnvelopePolicy,
    RpcMetadata,
    _freeze,
)
from effect.schema.writer import PreparedJsonWriterPool
from effect.schema.prepared_writer import PreparedJsonWriterCapacity
from effect.schema.json import (
    PreparedJsonParserPool,
    PreparedJsonParserCapacity,
    PreparedJsonValue,
    JsonParser,
)
from effect.schema.validation_pool import (
    PreparedJsonValidationPool,
    PreparedJsonValidationCapacity,
)
from effect.schema.owned_writer import JsonWriter
from effect.schema.issue import SchemaIssue, SchemaIssueKind
from effect.schema.context import (
    ParseLimits,
    ParsePolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from effect.encoding.frame import FramePolicy
from effect.core.encoded import EncodedBytes
from effect.core.computation import HasMemory, EffectConstruction
from effect.core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from effect.core.capture import UnsafeAuditedCapture
from effect.runtime.poll import PendingOperation, RunContext
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    SharedSlot,
)
from effect.memory.buffer import PreparedValues


@fieldwise_init
struct Domain(Movable):
    var flag: Bool


@fieldwise_init
struct Counters(Movable):
    var reserve: Atomic[Int]
    var write: Atomic[Int]
    var dispatch: Atomic[Int]


@fieldwise_init
struct Codec(PreparedRpcPayloadCodec):
    comptime Request = Bool
    comptime Success = Bool
    comptime DomainError = Domain
    var counters: SharedSlot[Counters]

    def write_request(self, value: Bool, mut to: JsonWriter) raises SchemaIssue:
        if self.counters.value().reserve.load() == 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        _ = self.counters._unsafe_mut_pointer()[].write.fetch_add(1)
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

    def write_error(self, value: Domain, mut to: JsonWriter) raises SchemaIssue:
        to.boolean(value.flag)

    def read_error[
        origin: ImmOrigin
    ](self, from_: PreparedJsonValue[origin]) raises SchemaIssue -> Domain:
        return Domain(from_.as_bool())


@fieldwise_init
struct Native(PendingOperation, UnsafeAuditedCapture):
    comptime A = PreparedRpcExchange
    comptime E = FailureReason[MemoryError]
    var exchange: Optional[PreparedRpcExchange]
    var response: EncodedBytes
    var interrupted: Bool
    var failure: Bool
    var waited: Bool

    @staticmethod
    def audit_capture():
        pass

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self.interrupted = True

    def settle_driver_loss(mut self) -> Self.E:
        self.exchange = None
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not self.exchange:
            return None
        if self.failure and not self.waited:
            self.waited = True
            return None
        if self.failure:
            self.exchange = None
            return Outcome[Self.A, Self.E].failure(
                .expected(MemoryError(MemoryError.NoSlot))
            )
        if self.interrupted:
            self.exchange = None
            return Outcome[Self.A, Self.E].failure(.interrupted())
        try:
            self.exchange.value().append_response(self.response.as_span())
        except error:
            self.exchange = None
            return Outcome[Self.A, Self.E].failure(.expected(error^))
        return Outcome[Self.A, Self.E].success(self.exchange.take())


@fieldwise_init
struct Channel(PreparedRpcChannel):
    comptime Reservation = EncodedBytes
    comptime Error = MemoryError
    comptime Operation = Native
    var response: EncodedBytes
    var counters: SharedSlot[Counters]
    var failure: Bool

    def try_reserve(
        self, exchange: PreparedRpcExchange
    ) raises MemoryError -> EncodedBytes:
        if self.response.byte_length() > exchange.response_capacity():
            raise MemoryError(
                MemoryError.ValueTooLarge,
                self.response.byte_length(),
                exchange.response_capacity(),
            )
        var owned = self.response.try_clone()
        _ = self.counters._unsafe_mut_pointer()[].reserve.fetch_add(1)
        return owned^

    def exchange(
        self, var reservation: EncodedBytes, var exchange: PreparedRpcExchange
    ) -> Native:
        _ = self.counters._unsafe_mut_pointer()[].dispatch.fetch_add(1)
        return Native(
            Optional(exchange^), reservation^, False, self.failure, False
        )


@fieldwise_init
struct Environment(HasMemory):
    var controls: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls


def main() raises:
    var wc = PreparedJsonWriterCapacity(8, 4096, 1024, 32, 16, 16, 8)
    var pc = PreparedJsonParserCapacity(128, 4096, 16, 4)
    var vc = PreparedJsonValidationCapacity(2, 16)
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
    var controls = PreparedMemory(256, max(schema_bytes, exchange_bytes))
    var plan = MemoryPlan(schema_bytes, backing=controls)
    var writers = PreparedJsonWriterPool.prepare(plan, wc, controls)
    var parser = PreparedJsonParserPool.prepare(plan, pc, controls, writers)
    var validation = PreparedJsonValidationPool.prepare(plan, vc, writers)
    var wire = PreparedRpcWire.new(writers^, parser^, validation^)
    var exchange_plan = MemoryPlan(exchange_bytes, backing=controls)
    var memory = PreparedRpcMemory.prepare(exchange_plan, capacity)
    var operation_name = _freeze("prepared.unary".as_bytes(), controls)
    var call_name = _freeze("one".as_bytes(), controls)
    var id: OperationId
    var call: RpcCallId
    try:
        id = OperationId.from_bytes(operation_name^)
    except error:
        raise Error("operation")
    try:
        call = RpcCallId.from_bytes(call_name^)
    except error:
        raise Error("call")
    var version: RpcVersion
    try:
        version = RpcVersion(UInt32(1))
    except error:
        raise Error("version")
    var frame: FramePolicy
    try:
        frame = FramePolicy(4096)
    except error:
        raise Error("frame")
    var limits = ParseLimits(4096, 16, 128, 64, 16)
    var policy = RpcEnvelopePolicy(frame^, limits)
    var ordinary = JsonParser(controls)
    var payload: type_of(
        ordinary.parse(
            "true".as_bytes(),
            ParsePolicy(
                limits,
                SchemaErrorMode.first(),
                UnknownFields.reject(),
                DuplicateFields.reject(),
            ),
        )
    )
    try:
        payload = ordinary.parse(
            "true".as_bytes(),
            ParsePolicy(
                limits,
                SchemaErrorMode.first(),
                UnknownFields.reject(),
                DuplicateFields.reject(),
            ),
        )
    except error:
        raise Error("payload")
    var envelope = RpcEnvelope(
        id.try_clone(),
        version,
        call.try_clone(),
        RpcEnvelopeKind.success(),
        None,
        payload^,
        RpcMetadata.empty(controls),
    )
    var response: type_of(envelope.encode(policy, controls))
    try:
        response = envelope.encode(policy, controls)
    except error:
        raise Error("reply")
    var bytes: type_of(response^.into_bytes())
    try:
        bytes = response^.into_bytes()
    except error:
        raise Error("reply bytes")
    var counters = (
        controls.reserve[Counters]()
        .initialize(Counters(Atomic(0), Atomic(0), Atomic(0)))
        .share()
    )
    var operation: PreparedRpcOperation[Codec]
    try:
        operation = PreparedRpcOperation[Codec].new(
            RpcOperationSpec(id^, version, RpcOperationKind.Unary),
            limits,
            Codec(counters.try_clone()),
        )
    except error:
        raise Error("prepared operation")
    var owner = (
        controls.reserve[PreparedRpcOperation[Codec]]()
        .initialize(operation^)
        .share()
    )
    var client = PreparedRpcClient[Codec].new(owner^, policy, wire^, memory^)
    var channel = (
        controls.reserve[Channel]()
        .initialize(
            Channel(
                _freeze(bytes.as_slice(), controls), counters.try_clone(), False
            )
        )
        .share()
    )
    comptime CallError = PreparedRpcClientError[Domain, MemoryError]
    var construction = EffectConstruction[CallError, Environment](
        controls.try_clone(), CallError.memory
    )
    var request = controls.reserve[Bool]().initialize(True).share()
    var metadata = (
        controls.reserve[PreparedValues[PreparedRpcMetadataEntry]]()
        .initialize(PreparedValues[PreparedRpcMetadataEntry].empty())
        .share()
    )
    var program = client.call[Environment, Channel](
        construction, channel, request, call, metadata
    )
    assert_equal(counters.value().write.load(), 0)
    assert_equal(counters.value().dispatch.load(), 0)
    var env = Environment(controls.try_clone())
    var result = program._unsafe_run_exit(env)
    var success: Bool
    try:
        success = result^.take()
    except error:
        raise Error("prepared call")
    assert_true(success)
    assert_equal(counters.value().reserve.load(), 1)
    assert_equal(counters.value().write.load(), 1)
    assert_equal(counters.value().dispatch.load(), 1)
    cancellation_priority(
        client, channel, request, call, metadata, controls, env, counters
    )


from effect.rpc.prepared.client import _Start, _encode


def cancellation_priority(
    client: PreparedRpcClient[Codec],
    channel: SharedSlot[Channel],
    request: SharedSlot[Bool],
    call: RpcCallId,
    metadata: SharedSlot[PreparedValues[PreparedRpcMetadataEntry]],
    controls: PreparedMemory,
    mut env: Environment,
    counters: SharedSlot[Counters],
) raises:
    var failing = (
        controls.reserve[Channel]()
        .initialize(
            Channel(
                channel.value().response.try_clone(), counters.try_clone(), True
            )
        )
        .share()
    )
    var capture = _Start[Codec, Channel](
        client.try_clone(),
        failing.try_clone(),
        request.try_clone(),
        call.try_clone(),
        metadata.try_clone(),
        controls.try_clone(),
    )
    var encoded: type_of(_encode(capture))
    try:
        encoded = _encode(capture)
    except:
        raise Error("accepted provider setup")
    var pending = encoded^.into_pending(failing.value())
    var context = RunContext()
    var first = pending.poll(context)
    assert_true(not first)
    context.request_cancel()
    var terminal = pending.poll(context)
    assert_true(Bool(terminal))
    var outcome = terminal.take()
    var interrupted = False
    try:
        _ = outcome^.take()
    except reason:
        interrupted = reason.is_interrupted()
    assert_true(interrupted)
