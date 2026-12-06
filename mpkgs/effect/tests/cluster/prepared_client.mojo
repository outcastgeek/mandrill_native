"""Prepared client encodes into its store and observes the same regional reply."""
from std.testing import assert_true, assert_equal
from effect.cluster.prepared_client import (
    PreparedClusterClient,
    PreparedClusterSubmission,
)
from effect.cluster.memory_store.prepared import MemoryClusterMessageStore
from effect.cluster.typed import ClusterAddress
from effect.cluster.identity import (
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
    ClusterRequestId,
    ClusterObserverId,
    ActivationId,
)
from effect.cluster.types import (
    AcceptancePolicy,
    MessageAcceptance,
    ActivationOutcome,
    PreparedClusterClaims,
)
from effect.cluster.client_types import ClusterPoll
from effect.core.outcome import Outcome
from effect.core.encoded import EncodedBytes
from effect.core.identity import _ErasedIdentity
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.rpc.prepared.client import (
    PreparedRpcPayloadCodec,
    PreparedRpcOperation,
)
from effect.rpc.prepared.wire import (
    PreparedRpcWire,
    PreparedRpcHeader,
    PreparedRpcMetadataEntry,
)
from effect.rpc.definition import (
    RpcOperationSpec,
    RpcOperationKind,
    OperationId,
    RpcCallId,
    RpcVersion,
)
from effect.rpc.wire import RpcEnvelopePolicy, RpcEnvelopeKind, _freeze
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
from effect.schema.context import ParseLimits
from effect.schema.owned_writer import JsonWriter
from effect.schema.issue import SchemaIssue
from effect.memory.storage import PreparedMemory, MemoryPlan
from effect.time.duration import UtcMillis, Duration
from effect.encoding.frame import FramePolicy


struct Domain(KeyDomain):
    comptime TAG = "prepared-cluster-client"


@fieldwise_init
struct Codec(PreparedRpcPayloadCodec):
    comptime Request = Bool
    comptime Success = Bool
    comptime DomainError = Bool

    def write_request(
        self, value: Bool, mut writer: JsonWriter
    ) raises SchemaIssue:
        writer.boolean(value)

    def read_request[
        origin: ImmOrigin
    ](self, value: PreparedJsonValue[origin]) raises SchemaIssue -> Bool:
        return value.as_bool()

    def write_success(
        self, value: Bool, mut writer: JsonWriter
    ) raises SchemaIssue:
        writer.boolean(value)

    def read_success[
        origin: ImmOrigin
    ](self, value: PreparedJsonValue[origin]) raises SchemaIssue -> Bool:
        return value.as_bool()

    def write_error(
        self, value: Bool, mut writer: JsonWriter
    ) raises SchemaIssue:
        writer.boolean(value)

    def read_error[
        origin: ImmOrigin
    ](self, value: PreparedJsonValue[origin]) raises SchemaIssue -> Bool:
        return value.as_bool()


@fieldwise_init
struct WriteSuccess(Movable, def(mut JsonWriter) raises SchemaIssue -> None):
    def __call__(self, mut writer: JsonWriter) raises SchemaIssue:
        writer.boolean(True)


comptime Store = MemoryClusterMessageStore[_ErasedIdentity, 2, 1, 2, 2]


def main() raises:
    var wc = PreparedJsonWriterCapacity(8, 4096, 1024, 32, 16, 16, 8)
    var pc = PreparedJsonParserCapacity(128, 4096, 16, 4)
    var vc = PreparedJsonValidationCapacity(2, 16)
    var schema_bytes = (
        wc.storage_bytes()
        + pc.storage_bytes()
        + vc.storage_bytes()
        + PreparedMemory.storage_bytes(0, 0)
    )
    var store_bytes = Store.storage_bytes(6, 4105, 2)
    var controls = PreparedMemory(512, max(schema_bytes, store_bytes))
    var schema_plan = MemoryPlan(schema_bytes, backing=controls)
    var writers = PreparedJsonWriterPool.prepare(schema_plan, wc, controls)
    var parser = PreparedJsonParserPool.prepare(
        schema_plan, pc, controls, writers
    )
    var validation = PreparedJsonValidationPool.prepare(
        schema_plan, vc, writers
    )
    var wire = PreparedRpcWire.new(writers^, parser^, validation^)
    var plan = MemoryPlan(store_bytes, backing=controls)
    var store = Store.prepare(plan, controls, 1024, 256, 6, 4105, 2)
    var namespace = KeyNamespace[Domain]("client", controls)
    var key = StableKey[Domain].new(namespace, UInt64(1), controls)
    var text = _freeze("entity".as_bytes(), controls)
    var kind: ClusterEntityType
    try:
        kind = ClusterEntityType.from_bytes(text^)
    except:
        raise Error("entity")
    var address = ClusterAddress(
        kind^,
        ClusterEntityId.from_stable(key.try_clone()),
        ClusterShardId.from_stable(key.try_clone()),
    )
    var request = ClusterRequestId.from_stable(key.try_clone())
    var observer = ClusterObserverId.from_stable(key.try_clone())
    var activation = ActivationId.from_stable(key^)
    var operation_name = _freeze("prepared.cluster".as_bytes(), controls)
    var id: OperationId
    try:
        id = OperationId.from_bytes(operation_name^)
    except:
        raise Error("operation")
    var call_name = _freeze("call".as_bytes(), controls)
    var call: RpcCallId
    try:
        call = RpcCallId.from_bytes(call_name^)
    except:
        raise Error("call")
    var version: RpcVersion
    try:
        version = RpcVersion(1)
    except:
        raise Error("version")
    var frame: FramePolicy
    try:
        frame = FramePolicy(4096)
    except:
        raise Error("frame")
    var limits = ParseLimits(4096, 16, 128, 64, 16)
    var policy = RpcEnvelopePolicy(frame^, limits)
    var operation = PreparedRpcOperation[Codec].new(
        RpcOperationSpec(id^, version, RpcOperationKind.Unary), limits, Codec()
    )
    var owner = (
        controls.reserve[PreparedRpcOperation[Codec]]()
        .initialize(operation^)
        .share()
    )
    var client = PreparedClusterClient[Codec].new(
        owner^, policy, wire.try_clone()
    )
    var value = True
    var acceptance_policy: AcceptancePolicy
    try:
        acceptance_policy = AcceptancePolicy(
            Duration(100), Duration(100), UInt32(3), AcceptancePolicy.Reject
        )
    except:
        raise Error("acceptance policy")
    var submission = PreparedClusterSubmission(
        address.try_clone(),
        request.try_clone(),
        Pointer(to=value),
        Pointer(to=call),
        None,
        UtcMillis(0),
        acceptance_policy,
    )
    var acceptance: MessageAcceptance
    try:
        acceptance = client.submit(store, submission^)
    except:
        raise Error("submit")
    assert_equal(acceptance.kind, MessageAcceptance.Accepted)
    var pending: ClusterPoll[Bool, Bool]
    var pending_address = address.try_clone()
    var pending_request = request.try_clone()
    var pending_observer = observer.try_clone()
    try:
        pending = client.poll(
            store, pending_address^, pending_request^, pending_observer^, call
        )
    except:
        raise Error("pending")
    assert_true(pending.is_pending())
    var raw_address = address.try_clone()._erase()
    var activated: ActivationOutcome[_ErasedIdentity]
    try:
        activated = store.base.activate_now(
            raw_address,
            _ErasedIdentity.from_stable[ActivationId.RoleType, 26](activation^),
            0,
            100,
        )
    except:
        raise Error("activate")
    var claims: PreparedClusterClaims[_ErasedIdentity, EncodedBytes, 2]
    try:
        claims = store.base.claim_now(activated.lease.owner, 1, 50, 1)
    except:
        raise Error("claim")
    var claim = claims.entries[0].take()
    var token = claim^.take_token()
    var reply = store.reserve_prepared_payload()
    var encoder = wire.reserve_encode(policy, limits)
    var header = PreparedRpcHeader[origin_of(client, call)](
        client.operation.value().spec().id.as_str(),
        version,
        call.as_str(),
        RpcEnvelopeKind.success(),
        None,
    )
    var metadata = Span[
        mut=False, PreparedRpcMetadataEntry, origin_of(client)
    ]()
    try:
        encoder^.encode(header, metadata, reply.buffer_mut(), WriteSuccess())
    except:
        raise Error("reply encode")
    var saved = reply^.into_encoded()
    var changed: Bool
    try:
        changed = store.base.complete_now(token, 0, saved, 2)
    except:
        raise Error("complete")
    assert_true(changed)
    var result: ClusterPoll[Bool, Bool]
    try:
        result = client.poll(store, address^, request^, observer^, call)
    except:
        raise Error("poll")
    var completed: Outcome[Bool, Bool]
    try:
        completed = result^.take_completed()
    except:
        raise Error("completed")
    try:
        assert_true(completed^.take())
    except:
        raise Error("success")
