"""Canonical activation lifecycle shares the prepared message store gate."""
from std.testing import assert_true, assert_equal
from effect.cluster.activation import (
    HasClusterActivationStore,
    activate,
    renew,
    passivate,
    abandon,
    inspect_activation,
    ActivationOutcome,
    ActivationStatus,
    ActivationLease,
    PassivationOutcome,
)
from effect.cluster.typed import (
    PreparedClusterStore,
    ClusterAddress,
    ClusterOwner,
)
from effect.cluster.identity import (
    ActivationId,
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
)
from effect.cluster.types import ClusterError
from effect.core.encoded import EncodedBytes
from effect.core.computation import EffectConstruction, HasMemory
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.memory.storage import PreparedMemory, MemoryError
from effect.rpc.wire import _freeze
from effect.time.duration import UtcMillis


struct App(KeyDomain):
    comptime TAG = "activation"


@fieldwise_init
struct Environment(HasClusterActivationStore, HasMemory):
    comptime ActivationStore = PreparedClusterStore[EncodedBytes, 2, 1]
    var controls: PreparedMemory
    var store: Self.ActivationStore

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def cluster_activation_store(ref self) -> ref[self] Self.ActivationStore:
        return self.store


def capacity(error: MemoryError) -> ClusterError:
    return ClusterError.from_memory(error)


def main() raises:
    var memory = PreparedMemory(128, 65536)
    var namespace: KeyNamespace[App]
    try:
        namespace = KeyNamespace[App]("entity", memory)
    except:
        raise Error("namespace")
    var key: StableKey[App]
    try:
        key = StableKey[App].new(namespace, UInt64(7), memory)
    except:
        raise Error("identity")
    var name = _freeze("entity".as_bytes(), memory)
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
    var activation = ActivationId.from_stable(key.try_clone())
    var env = Environment(
        memory.try_clone(),
        Environment.ActivationStore.prepare(memory, 4096, 4096),
    )
    var selected = EffectConstruction[ClusterError, Environment](
        memory.try_clone(), capacity
    )
    var acquired = activate[Environment](
        selected, address.try_clone(), activation^, UtcMillis(10), UtcMillis(20)
    )._unsafe_run_exit(env)
    var owner: ClusterOwner
    var outcome: ActivationOutcome
    try:
        outcome = acquired^.take()
    except:
        raise Error("activate")
    assert_true(outcome.is_activated())
    assert_equal(outcome.recoverable_claims().or_else(UInt(0)), UInt(0))
    owner = outcome^.take_lease().take_owner()
    var renewed = renew[Environment](
        selected, owner.try_clone(), UtcMillis(11), UtcMillis(30)
    )._unsafe_run_exit(env)
    var lease: ActivationLease
    try:
        lease = renewed^.take()
    except:
        raise Error("renew")
    assert_equal(lease.lease_until.value(), Int64(30))
    var status = inspect_activation[Environment](
        selected, address.try_clone()
    )._unsafe_run_exit(env)
    var inspection: Optional[ActivationStatus]
    try:
        inspection = status^.take()
    except:
        raise Error("inspect")
    assert_true(inspection.value().phase.is_active())
    var stopped = passivate[Environment](
        selected, owner.try_clone(), UtcMillis(12)
    )._unsafe_run_exit(env)
    var passivated: PassivationOutcome
    try:
        passivated = stopped^.take()
    except:
        raise Error("passivate")
    assert_true(passivated.is_passivated())
    var repeated = passivate[Environment](
        selected, owner.try_clone(), UtcMillis(13)
    )._unsafe_run_exit(env)
    var already: PassivationOutcome
    try:
        already = repeated^.take()
    except:
        raise Error("already passivated")
    assert_true(already.is_already_passivated())
    var abandoned = abandon[Environment](
        selected, owner^, UtcMillis(14)
    )._unsafe_run_exit(env)
    var changed: Bool
    try:
        changed = abandoned^.take()
    except:
        raise Error("abandon")
    assert_true(changed)
