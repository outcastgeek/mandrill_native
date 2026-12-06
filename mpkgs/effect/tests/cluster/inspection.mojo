"""Public inspection and scan inputs never expose the internal identity carrier."""
from std.testing import assert_true, assert_equal
from effect.cluster import (
    MemoryClusterMessageStore,
    ClusterAddress,
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
    ClusterRequestId,
    AcceptedRequest,
    AcceptancePolicy,
    MessageAcceptance,
    HasClusterMessageStore,
    accept,
)
from effect.cluster.inspection import (
    MessageScan,
    inspect_message,
    scan_messages,
    inspect_prepared_message,
    scan_prepared_messages,
)
from effect.cluster.memory_store.snapshots import PreparedClusterStoreCapacity
from effect.cluster.activation_table import PreparedClusterActivationCapacity
from effect.cluster.memory_store.payload import PreparedClusterStoreError
from effect.cluster.types import ClusterError
from effect.core.computation import EffectConstruction, HasMemory
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError
from effect.rpc.wire import _freeze
from effect.time.duration import UtcMillis, Duration


struct Domain(KeyDomain):
    comptime TAG = "inspection"


@fieldwise_init
struct Environment(HasClusterMessageStore, HasMemory):
    comptime Store = MemoryClusterMessageStore[2, 1, 2, 1]
    var frames: PreparedMemory
    var store: Self.Store

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def cluster_message_store(ref self) -> ref[self] Self.Store:
        return self.store


def on_memory(error: MemoryError) -> PreparedClusterStoreError:
    return .memory(error)


def main() raises:
    var frames = PreparedMemory(1024, 65536)
    var capacity = PreparedClusterStoreCapacity(
        PreparedClusterActivationCapacity(1, 4096),
        2,
        2,
        1,
        4096,
        4096,
        8,
        128,
        2,
        2,
    )
    var plan = MemoryPlan(
        capacity.storage_bytes[Environment.Store.Key, 2, 1, 2, 1]()
        + PreparedMemory.storage_bytes(0, 0)
    )
    var store = Environment.Store.prepare(plan, frames, capacity)
    var env = Environment(frames.try_clone(), store.try_clone())
    var selected = EffectConstruction[PreparedClusterStoreError, Environment](
        frames.try_clone(), on_memory
    )
    var namespace = KeyNamespace[Domain]("request", frames)
    var key = StableKey[Domain].new(namespace, UInt64(1), frames)
    var name = _freeze("entity".as_bytes(), frames)
    var kind: ClusterEntityType
    try:
        kind = ClusterEntityType.from_bytes(name^)
    except:
        raise Error("entity type")
    var address = ClusterAddress(
        kind^,
        ClusterEntityId.from_stable(key.try_clone()),
        ClusterShardId.from_stable(key.try_clone()),
    )
    var request = ClusterRequestId.from_stable(key^)
    var policy: AcceptancePolicy
    try:
        policy = AcceptancePolicy(
            Duration.from_milliseconds(10),
            Duration.from_milliseconds(20),
            3,
            AcceptancePolicy.Reject,
        )
    except:
        raise Error("acceptance policy")
    var payload = _freeze("body".as_bytes(), frames)
    var program = accept[Environment, on_memory](
        AcceptedRequest(
            address.try_clone(),
            request.try_clone(),
            payload.try_clone(),
            None,
            UtcMillis(0),
            policy,
        ),
        frames,
    )
    var accepted = program._unsafe_run_exit(env)
    try:
        _ = accepted^.take()
    except:
        raise Error("acceptance")
    var ordinary = inspect_message(
        store, selected, address.try_clone(), request.try_clone()
    )._unsafe_run_exit(env)
    var message: type_of(ordinary^.take())
    try:
        message = ordinary^.take()
    except:
        raise Error("ordinary typed inspection")
    assert_true(Bool(message))
    assert_true(message.value().payload.equals(payload))
    var prepared = inspect_prepared_message(
        store, selected, address.try_clone(), request.try_clone()
    )._unsafe_run_exit(env)
    var snapshot: type_of(prepared^.take())
    try:
        snapshot = prepared^.take()
    except:
        raise Error("prepared typed inspection")
    assert_true(Bool(snapshot))
    assert_true(snapshot.value().payload.equals(payload))
    assert_true(snapshot.value().state.is_pending())
    var scan: MessageScan
    var selected_address = address.try_clone()
    try:
        scan = MessageScan.new(selected_address^, 2)
    except:
        raise Error("scan limit")
    var ordinary_scan = scan_messages(
        store, selected, scan.try_clone()
    )._unsafe_run_exit(env)
    var messages: type_of(ordinary_scan^.take())
    try:
        messages = ordinary_scan^.take()
    except:
        raise Error("ordinary typed scan")
    assert_equal(len(messages), 1)
    assert_true(messages.get(0).payload.equals(payload))
    var prepared_scan = scan_prepared_messages(
        store, selected, scan^
    )._unsafe_run_exit(env)
    var snapshots: type_of(prepared_scan^.take())
    try:
        snapshots = prepared_scan^.take()
    except:
        raise Error("prepared typed scan")
    assert_equal(len(snapshots), 1)
    assert_true(snapshots.get(0).payload.equals(payload))
    assert_true(snapshots.get(0).state.is_pending())
    var refused = False
    try:
        _ = MessageScan.new(address^, 0)
    except error:
        refused = error.code == ClusterError.CapacityExceeded
    assert_true(refused)
