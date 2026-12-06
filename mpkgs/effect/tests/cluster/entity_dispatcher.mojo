"""Address validation precedes the real typed handler; replies use canonical wire frames."""
from std.testing import assert_equal, assert_true
from rpc_typed import Env, Invoke
from effect.cluster.entity_dispatcher import (
    EntityDispatcher,
    EntityDispatchError,
)
from effect.cluster.typed import ClusterAddress
from effect.cluster.identity import (
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
)
from effect.cluster.types import (
    SavedReply,
    ReplyKind,
    ClusterError,
    AcceptancePolicy,
    HasClusterMessageStore,
    MessageAcceptance,
)
from effect.cluster.typed import (
    PreparedClusterStore,
    AcceptedRequest,
    ClaimOptions,
    accept,
    activate,
    claim,
)
from effect.cluster.identity import ClusterRequestId, ActivationId
from effect.time.duration import UtcMillis, Duration
from effect.core.encoded import EncodedBytes
from effect.core.computation import EffectConstruction, Effect, HasMemory
from effect.core.outcome import Outcome
from effect.memory.storage import MemoryError
from effect.cluster.executor import ClusterExecutor
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)
from effect.data.primary_key import StableKey, KeyDomain
from effect.rpc.typed_handler import RpcHandler
from effect.rpc.typed_operation import RpcOperation
from effect.rpc.definition import OperationId, RpcVersion, RpcCallId
from effect.rpc.wire import RpcEnvelopePolicy, encode_request, decode_envelope
from effect.encoding.frame import FramePolicy, complete_frames
from effect.schema.scalar import json_i64, json_bool
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.context import ParseLimits
from effect.schema.json import JsonValue
from effect.workflow.codec import immutable_bytes
from effect.memory.storage import PreparedMemory


struct App(KeyDomain):
    comptime TAG = "app"


struct Errors(FailurePolicy):
    comptime E = EntityDispatchError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return .input_consumed()

    def interruption(self) -> Self.E:
        return .input_consumed()

    def defect(self, var reason: Defect) -> Self.E:
        return .input_consumed()

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return .input_consumed()

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        return .input_consumed()


def accepts(address: ClusterAddress, request: Int64) -> Bool:
    return request != 99


@fieldwise_init
struct Accept(Movable, def(ClusterAddress, Int64) -> Bool):
    var rejected: Int64

    def __call__(self, address: ClusterAddress, request: Int64) -> Bool:
        return request != self.rejected


def bool_memory(error: MemoryError) -> Int64:
    return Int64(error.code)


def toggle(request: Bool, mut env: Env) -> Outcome[Bool, Int64]:
    env.calls += 1
    return .success(not request)


@fieldwise_init
struct Toggle(Movable, def(var Bool) -> Effect[Bool, Int64, Env]):
    var memory: PreparedMemory

    def __call__(self, var request: Bool) -> Effect[Bool, Int64, Env]:
        try:
            var memory = self.memory.try_clone()
            return Effect[Bool, Int64, Env].leaf[Bool, toggle, bool_memory](
                request, memory
            )
        except error:
            return .refused(error^, bool_memory)


def execute_registered[
    X: ClusterExecutor
](executor: X, var address: ClusterAddress, var bytes: EncodedBytes) -> Effect[
    SavedReply[EncodedBytes], EntityDispatchError, Env
]:
    comptime assert (
        X.Environment == Env
        and X.Bytes == EncodedBytes
        and X.Error == EntityDispatchError
    ), "entity executor preserves encoded reply and closed errors"
    return rebind_var[
        Effect[SavedReply[EncodedBytes], EntityDispatchError, Env]
    ](executor.execute(address^, rebind_var[X.Bytes](bytes^)))


@fieldwise_init
struct StoreEnvironment(HasClusterMessageStore, HasMemory):
    comptime Store = PreparedClusterStore[EncodedBytes, 2, 1]
    var memory_owner: PreparedMemory
    var store: Self.Store

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_owner

    def cluster_message_store(ref self) -> ref[self] Self.Store:
        return self.store


def main() raises:
    var memory = PreparedMemory(4096, 262144)
    var key_memory = memory.try_clone()
    var encoded: Array[UInt8, 69] = [
        1,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        3,
        97,
        112,
        112,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        2,
        110,
        115,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        3,
        1,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        2,
        104,
        105,
        2,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        2,
        0,
        255,
        3,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        8,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        42,
    ]
    var key = StableKey[App].from_encoded(Span(encoded).as_imm(), key_memory)
    var kind: ClusterEntityType
    var id: OperationId
    var call: RpcCallId
    var version: RpcVersion
    var frame: FramePolicy
    var kind_bytes = immutable_bytes("entity".as_bytes(), memory)
    var id_bytes = immutable_bytes("entity.load".as_bytes(), memory)
    var call_bytes = immutable_bytes("call-1".as_bytes(), memory)
    try:
        kind = ClusterEntityType.from_bytes(kind_bytes^)
    except:
        raise Error("entity identity")
    try:
        id = OperationId.from_bytes(id_bytes^)
    except:
        raise Error("operation identity")
    try:
        call = RpcCallId.from_bytes(call_bytes^)
    except:
        raise Error("call identity")
    try:
        version = RpcVersion(UInt32(1))
    except:
        raise Error("version")
    try:
        frame = FramePolicy(4096)
    except:
        raise Error("frame")
    var request_key = key.try_clone()
    var activation_key = key.try_clone()
    var address = ClusterAddress(
        kind.try_clone(),
        ClusterEntityId.from_stable(key.try_clone()),
        ClusterShardId.from_stable(key^),
    )
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var policy = RpcEnvelopePolicy(frame^, limits)
    var operation = RpcOperation[Int64, Int64, Int64].unary(
        id^,
        version,
        BoxedPureCodec[Int64, JsonValue].from_codec(json_i64(memory), memory),
        BoxedPureCodec[Int64, JsonValue].from_codec(json_i64(memory), memory),
        BoxedPureCodec[Int64, JsonValue].from_codec(json_i64(memory), memory),
        limits,
        memory,
    )
    var handler = RpcHandler[Int64, Int64, Int64, Env].new(
        operation^, Invoke(memory.try_clone()), memory
    )
    var construction = EffectConstruction[EntityDispatchError, Env](
        memory.try_clone(), EntityDispatchError.memory
    )
    var initialized = EntityDispatcher[Env].from_addressed_handler(
        policy, kind, handler, Accept(99), construction
    )
    var dispatcher: EntityDispatcher[Env]
    try:
        dispatcher = initialized^.take()
    except:
        raise Error("addressed registration")
    var duplicate = dispatcher.register_addressed(kind, handler, accepts)
    assert_true(duplicate.is_failure())
    var env = Env(memory.try_clone(), 0)
    var requests: Array[Int, 3] = [5, -9, 99]
    for request in requests:
        var payload = (
            handler.operation().request_codec().encode_ref(Int64(request))
        )
        var encoded: type_of(
            encode_request(
                handler.operation().spec(), call, payload, policy, memory
            )
        )
        try:
            encoded = encode_request(
                handler.operation().spec(), call, payload, policy, memory
            )
        except:
            raise Error("wire encode")
        var description = execute_registered(
            dispatcher, address.try_clone(), encoded^
        )
        assert_equal(
            env.calls, 0 if request == 5 else (1 if request == -9 else 2)
        )
        var result = description.run(env, Errors())
        if request == 99:
            assert_true(result.is_failure())
            try:
                _ = result^.take()
            except error:
                assert_equal(error.kind(), EntityDispatchError.AddressMismatch)
        else:
            var reply: SavedReply[EncodedBytes]
            try:
                reply = result^.take()
            except:
                raise Error("dispatch")
            var framed: type_of(
                complete_frames(reply.payload.as_span(), policy.frame)
            )
            try:
                framed = complete_frames(reply.payload.as_span(), policy.frame)
            except:
                raise Error("reply frame")
            var envelope: type_of(
                decode_envelope(framed.payload, policy, memory)
            )
            try:
                envelope = decode_envelope(framed.payload, policy, memory)
            except:
                raise Error("reply envelope")
            var actual: Int64
            if request == 5:
                assert_equal(reply.kind, ReplyKind.Success.code())
                assert_true(envelope.kind.is_success())
                try:
                    actual = (
                        handler.operation()
                        .success_codec()
                        .decode_ref(envelope.payload)
                    )
                except:
                    raise Error("success payload")
                assert_equal(actual, Int64(12))
            else:
                assert_equal(reply.kind, ReplyKind.DomainError.code())
                assert_true(envelope.kind.is_domain_error())
                try:
                    actual = (
                        handler.operation()
                        .error_codec()
                        .decode_ref(envelope.payload)
                    )
                except:
                    raise Error("domain payload")
                assert_equal(actual, Int64(-9))
    assert_equal(env.calls, 2)
    # A different typed operation shares the same registry without payload erasure.
    var toggle_name = immutable_bytes("entity.toggle".as_bytes(), memory)
    var toggle_id: OperationId
    try:
        toggle_id = OperationId.from_bytes(toggle_name^)
    except:
        raise Error("toggle identity")
    var scalar: type_of(json_bool(memory))
    try:
        scalar = json_bool(memory)
    except:
        raise Error("bool scalar")
    var toggle_operation = RpcOperation[Bool, Bool, Int64].unary(
        toggle_id^,
        version,
        BoxedPureCodec[Bool, JsonValue].from_codec(scalar.try_clone(), memory),
        BoxedPureCodec[Bool, JsonValue].from_codec(scalar.try_clone(), memory),
        BoxedPureCodec[Int64, JsonValue].from_codec(json_i64(memory), memory),
        limits,
        memory,
    )
    var toggle_handler = RpcHandler[Bool, Bool, Int64, Env].new(
        toggle_operation.try_clone(), Toggle(memory.try_clone()), memory
    )
    var ordinary = dispatcher.register(kind, toggle_handler)
    assert_true(ordinary.is_success())
    var ordinary_first = EntityDispatcher[Env].from_handler(
        policy, kind, toggle_handler, construction
    )
    var ordinary_dispatcher: EntityDispatcher[Env]
    try:
        ordinary_dispatcher = ordinary_first^.take()
    except:
        raise Error("ordinary first registration")
    for selected in range(2):
        var payload: JsonValue
        try:
            payload = scalar.encode_ref(True)
        except:
            raise Error("bool input")
        var encoded: type_of(
            encode_request(
                toggle_operation.spec(), call, payload, policy, memory
            )
        )
        try:
            encoded = encode_request(
                toggle_operation.spec(), call, payload, policy, memory
            )
        except:
            raise Error("bool frame")
        var program: Effect[SavedReply[EncodedBytes], EntityDispatchError, Env]
        if selected == 0:
            program = execute_registered(
                dispatcher, address.try_clone(), encoded^
            )
        else:
            program = execute_registered(
                ordinary_dispatcher, address.try_clone(), encoded^
            )
        var outcome = program._unsafe_run_exit(env)
        var reply: SavedReply[EncodedBytes]
        try:
            reply = outcome^.take()
        except:
            raise Error("ordinary dispatch")
        assert_equal(reply.kind, ReplyKind.Success.code())
        var framed: type_of(
            complete_frames(reply.payload.as_span(), policy.frame)
        )
        try:
            framed = complete_frames(reply.payload.as_span(), policy.frame)
        except:
            raise Error("ordinary reply frame")
        var envelope: type_of(decode_envelope(framed.payload, policy, memory))
        try:
            envelope = decode_envelope(framed.payload, policy, memory)
        except:
            raise Error("ordinary reply envelope")
        assert_true(envelope.operation == toggle_operation.spec().id)
        assert_true(envelope.version == version)
        assert_true(envelope.call == call)
        assert_true(envelope.kind.is_success())
        try:
            assert_true(not scalar.decode_ref(envelope.payload))
        except:
            raise Error("ordinary reply payload")
    assert_equal(env.calls, 4)
    # The executor receives bytes claimed from the actual prepared message store.
    var store = StoreEnvironment.Store.prepare(memory, 512, 65536)
    var storage = StoreEnvironment(memory.try_clone(), store^)
    var accepted_payload: JsonValue
    try:
        accepted_payload = scalar.encode_ref(True)
    except:
        raise Error("accepted payload")
    var accepted_bytes: type_of(
        encode_request(
            toggle_operation.spec(), call, accepted_payload, policy, memory
        )
    )
    try:
        accepted_bytes = encode_request(
            toggle_operation.spec(), call, accepted_payload, policy, memory
        )
    except:
        raise Error("accepted frame")
    var acceptance: AcceptancePolicy
    try:
        acceptance = AcceptancePolicy(
            Duration.from_milliseconds(100),
            Duration.from_milliseconds(100),
            UInt32(3),
            AcceptancePolicy.Reject,
        )
    except:
        raise Error("acceptance policy")
    var accepting = accept[StoreEnvironment, ClusterError.from_memory](
        AcceptedRequest(
            address.try_clone(),
            ClusterRequestId.from_stable(request_key^),
            accepted_bytes^,
            None,
            UtcMillis(0),
            acceptance,
        ),
        memory,
    )
    var accepted_exit = accepting._unsafe_run_exit(storage)
    var accepted: MessageAcceptance
    try:
        accepted = accepted_exit^.take()
    except:
        raise Error("store acceptance")
    assert_equal(accepted.kind, MessageAcceptance.Accepted)
    var activating = activate[StoreEnvironment, ClusterError.from_memory](
        address.try_clone(),
        ActivationId.from_stable(activation_key^),
        UtcMillis(0),
        UtcMillis(100),
        memory,
    )
    var activated_exit = activating._unsafe_run_exit(storage)
    var activated: type_of(activated_exit^.take())
    try:
        activated = activated_exit^.take()
    except:
        raise Error("store activation")
    var claiming = claim[StoreEnvironment, ClusterError.from_memory](
        ClaimOptions(
            activated.lease.owner.try_clone(), UtcMillis(1), UtcMillis(50), 1
        ),
        memory,
    )
    var claims_exit = claiming._unsafe_run_exit(storage)
    var claims: type_of(claims_exit^.take())
    try:
        claims = claims_exit^.take()
    except:
        raise Error("store claim")
    var accepted_message: type_of(claims.take(0))
    try:
        accepted_message = claims.take(0)
    except:
        raise Error("claimed message")
    var token, payload, accepted_at = accepted_message^.into_parts()
    assert_equal(accepted_at.value(), Int64(0))
    var executing = execute_registered(
        dispatcher, token.address.try_clone(), payload^
    )
    var saved = executing._unsafe_run_exit(env)
    var saved_reply: SavedReply[EncodedBytes]
    try:
        saved_reply = saved^.take()
    except:
        raise Error("accepted entity execution")
    assert_equal(saved_reply.kind, ReplyKind.Success.code())
    assert_equal(env.calls, 5)
