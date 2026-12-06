"""Injected framed exchange, cold affine calls and distinct move-only error roles."""
from std.atomic import Atomic
from std.testing import assert_true, assert_equal
from std.utils import Variant
from effect.rpc.client import (
    RpcChannel,
    HasRpcChannel,
    RpcClient,
    RpcClientError,
)
from effect.rpc.typed_operation import RpcOperation
from effect.rpc.definition import OperationId, RpcCallId, RpcVersion
from effect.rpc.wire import (
    RpcEnvelope,
    RpcEnvelopeKind,
    RpcEnvelopePolicy,
    RpcMetadata,
    RpcWireError,
    decode_envelope,
    _freeze,
)
from effect.encoding.frame import FramePolicy
from effect.encoding.frame_parts import FrameParts
from effect.schema.scalar import json_i64
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.issue import SchemaIssue
from effect.schema.json import JsonValue
from effect.schema.context import ParseLimits
from effect.core.computation import Effect, EffectConstruction, Exit
from effect.core.outcome import Outcome
from effect.core.encoded import EncodedBytes
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    SharedSlot,
)
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.memory.frames import RunFrames
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.concurrent.semaphore import SemaphoreMemory, PositiveWeight


struct RequestTag:
    pass


struct ResponseTag:
    pass


struct DomainTag:
    pass


@fieldwise_init
struct Number[Tag: AnyType](Movable):
    var value: Int64


comptime Request = Number[RequestTag]
comptime Response = Number[ResponseTag]
comptime Domain = Number[DomainTag]


@fieldwise_init
struct Failure(Movable):
    var code: Int


struct Backend(Movable, UnsafeAuditedCapture):
    var _arm: Variant[Failure, MemoryError, RpcWireError]

    def __init__(
        out self, var arm: Variant[Failure, MemoryError, RpcWireError]
    ):
        self._arm = arm^

    @staticmethod
    def audit_capture():
        pass

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    @staticmethod
    def wire(var error: RpcWireError) -> Self:
        return Self(error^)

    @staticmethod
    def failed(code: Int) -> Self:
        return Self(Failure(code))

    def code(self) -> Int:
        return self._arm[Failure].code


@fieldwise_init
struct Facts(Movable):
    var exchanges: Atomic[Int]
    var metadata: Atomic[Int]
    var fail: Atomic[Int]


@fieldwise_init
struct Channel(RpcChannel):
    comptime Error = Backend
    var response: EncodedBytes
    var policy: RpcEnvelopePolicy
    var facts: SharedSlot[Facts]

    def exchange[
        R: HasMemory
    ](self, var request: FrameParts, controls: PreparedMemory) -> Effect[
        EncodedBytes, Backend, R
    ]:
        var storage: PreparedMemory
        try:
            storage = controls.try_clone()
        except error:
            return .refused(error^, Backend.memory)
        var selected = EffectConstruction[Backend, R](storage^, Backend.memory)
        _ = self.facts._unsafe_mut_pointer()[].exchanges.fetch_add(1)
        var header, payload = request.segments()
        var envelope: RpcEnvelope
        try:
            envelope = decode_envelope(payload, self.policy, controls)
        except error:
            return .from_result_once_with_storage(
                selected, .failure(Backend.wire(error^))
            )
        self.facts._unsafe_mut_pointer()[].metadata.store(
            len(envelope.metadata)
        )
        if self.facts.value().fail.load() != 0:
            return .from_result_once_with_storage(
                selected, .failure(Backend.failed(73))
            )
        var response: EncodedBytes
        try:
            response = self.response.try_clone()
        except error:
            return .construction_refused(selected, error^)
        return .from_result_once_with_storage(selected, .success(response^))


@fieldwise_init
struct Environment(HasMemory, HasRpcChannel):
    comptime Channel = Channel
    var frames: PreparedMemory
    var channel: Self.Channel

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def rpc_channel(ref self) -> ref[self] Self.Channel:
        return self.channel


from effect.memory.storage import HasMemory

comptime ErrorType = RpcClientError[Domain, Backend]


def capacity(error: MemoryError) -> ErrorType:
    return .wire(RpcWireError.memory(error))


struct Instances:
    pass


def codec[
    T: AnyType
](memory: PreparedMemory) raises -> BoxedPureCodec[Number[T], JsonValue]:
    var decoder = json_i64(memory)
    var encoder = json_i64(memory)
    var ast = decoder.ast().try_clone()

    def decode(
        value: JsonValue,
    ) {var decoder^} -> Outcome[Number[T], SchemaIssue]:
        try:
            return .success(Number[T](decoder.decode_unconfigured(value)))
        except issue:
            return .failure(issue^)

    def encode(
        value: Number[T],
    ) {var encoder^} -> Outcome[JsonValue, SchemaIssue]:
        try:
            return .success(encoder.encode_unconfigured(value.value))
        except issue:
            return .failure(issue^)

    return BoxedPureCodec[Number[T], JsonValue].with_ast(
        ast^, decode^, encode^, memory
    )


def response(
    operation: RpcOperation[Request, Response, Domain],
    call: RpcCallId,
    domain: Bool,
    policy: RpcEnvelopePolicy,
    memory: PreparedMemory,
) raises -> EncodedBytes:
    var scalar = json_i64(memory)
    var payload: JsonValue
    try:
        payload = scalar.encode_unconfigured(Int64(91) if domain else Int64(7))
    except:
        raise Error("payload")
    var envelope = RpcEnvelope(
        operation.spec().id.try_clone(),
        operation.spec().version,
        call.try_clone(),
        RpcEnvelopeKind.domain_error() if domain else RpcEnvelopeKind.success(),
        None,
        payload^,
        RpcMetadata.empty(memory),
    )
    var frame: FrameParts
    try:
        frame = envelope.encode(policy, memory)
    except:
        raise Error("response frame")
    var bytes: type_of(frame^.into_bytes())
    try:
        bytes = frame^.into_bytes()
    except:
        raise Error("response bytes")
    return _freeze(bytes.as_slice(), memory)


def main() raises:
    comptime assert not conforms_to(Request, Copyable)
    comptime assert not conforms_to(Response, Copyable)
    comptime assert not conforms_to(Domain, Copyable)
    comptime assert not conforms_to(Backend, Copyable)
    var memory = PreparedMemory(2048, 65536)
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var id: OperationId
    var id_bytes = _freeze("client.echo".as_bytes(), memory)
    try:
        id = OperationId.from_bytes(id_bytes^)
    except:
        raise Error("operation")
    var call: RpcCallId
    var call_bytes = _freeze("call-one".as_bytes(), memory)
    try:
        call = RpcCallId.from_bytes(call_bytes^)
    except:
        raise Error("call")
    var version: RpcVersion
    try:
        version = RpcVersion(1)
    except:
        raise Error("version")
    var operation = RpcOperation[Request, Response, Domain].unary(
        id^,
        version,
        codec[RequestTag](memory),
        codec[ResponseTag](memory),
        codec[DomainTag](memory),
        limits,
        memory,
    )
    var frame: FramePolicy
    try:
        frame = FramePolicy(8192)
    except:
        raise Error("policy")
    var policy = RpcEnvelopePolicy(frame^, ParseLimits(8192, 32, 512, 128, 16))
    var facts = (
        memory.reserve[Facts]()
        .initialize(Facts(Atomic(0), Atomic(0), Atomic(0)))
        .share()
    )
    var success = response(operation, call, False, policy, memory)
    var env = Environment(
        memory.try_clone(), Channel(success^, policy.copy(), facts.try_clone())
    )
    var slots = MemoryPlan(
        SemaphoreMemory.storage_bytes(2, 2)
        + PreparedMemory.storage_bytes(0, 0),
        backing=memory,
    )
    var layout = SemaphoreMemory.instance_layout()
    var region = slots.partition(
        Partition[Instances](2, layout.size(), layout.alignment())
    )
    var maximum: PositiveWeight
    try:
        maximum = PositiveWeight(1)
    except:
        raise Error("permit count")
    var semaphores: SemaphoreMemory
    try:
        semaphores = SemaphoreMemory.prepare(
            region^, memory, maximum, 2, memory
        )
    except:
        raise Error("semaphore memory")
    var client: RpcClient[Request, Response, Domain, Backend]
    try:
        client = RpcClient[Request, Response, Domain, Backend].new(
            operation.try_clone(), policy, maximum, semaphores
        )
    except:
        raise Error("client")
    var second: RpcClient[Request, Response, Domain, Backend]
    try:
        second = RpcClient[Request, Response, Domain, Backend].new_with_memory(
            operation.try_clone(), policy, maximum, semaphores
        )
    except:
        raise Error("second client")
    var plan = MemoryPlan(8 * 1024 * 1024)
    var cleanup_frames = PreparedMemory(256, 65536)
    var cleanup = PreparedCleanupConfig[ErrorType].new(
        PreparedCleanupPool[ErrorType].prepare(plan, 16, 16),
        cleanup_frames.try_clone(),
    )
    var scopes = PreparedScopePool[ErrorType].prepare(
        plan, 2, PreparedScopeLimits(4, 1), memory
    )
    scopes = scopes^.with_cleanup(cleanup^)
    var execution = PreparedScopedExecution[ErrorType].try_new(
        scopes, RunFrames(memory.try_clone(), cleanup_frames.try_clone())
    )
    var construction = EffectConstruction[ErrorType, Environment](
        memory.try_clone(), capacity
    )
    var metadata = RpcMetadata.empty(memory)
    metadata.insert("trace", "client")
    var program = client.call[Environment](
        construction, execution, Request(5), call.try_clone(), metadata^
    )
    assert_equal(facts.value().exchanges.load(), 0)
    var result = program._unsafe_run_exit(env)
    var value: Response
    try:
        value = result^.take()
    except:
        raise Error("client success")
    assert_equal(value.value, Int64(7))
    assert_equal(facts.value().metadata.load(), 1)
    assert_equal(client.admission.available_now(), 1)
    var replay = program._unsafe_run_exit(env)
    var consumed = False
    try:
        _ = replay^.take()
    except reason:
        try:
            consumed = reason^.take_expected().kind() == ErrorType.InputConsumed
        except:
            raise Error("expected consumed")
    assert_true(consumed)
    facts._unsafe_mut_pointer()[].fail.store(1)
    var uncertain = second.call_with_storage[Environment](
        construction,
        execution,
        Request(6),
        call.try_clone(),
        RpcMetadata.empty(memory),
    )
    var failed = uncertain._unsafe_run_exit(env)
    var expected: Optional[ErrorType] = None
    try:
        _ = failed^.take()
    except reason:
        try:
            expected = reason^.take_expected()
        except:
            raise Error("expected transport error")
    assert_equal(expected.value().kind(), ErrorType.UncertainTransport)
    assert_equal(expected.value().uncertain_source().code(), 73)
    assert_true(expected.value().uncertain_call().is_success())
    assert_equal(second.admission.available_now(), 1)
    facts._unsafe_mut_pointer()[].fail.store(0)
    env.channel.response = response(operation, call, True, policy, memory)
    var domain = client.call[Environment](
        construction, execution, Request(8), call^, RpcMetadata.empty(memory)
    )
    var rejected = domain._unsafe_run_exit(env)
    var failure: Optional[ErrorType] = None
    try:
        _ = rejected^.take()
    except reason:
        try:
            failure = reason^.take_expected()
        except:
            raise Error("expected domain")
    assert_equal(failure.value().kind(), ErrorType.Domain)
    assert_equal(failure.value().domain_error().value, Int64(91))
    assert_equal(client.admission.available_now(), 1)
