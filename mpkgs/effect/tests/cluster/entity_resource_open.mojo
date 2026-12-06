"""Live resources are fenced after acquisition and released by activation scope."""
from std.testing import assert_equal, assert_true
from effect.cluster.entity_resource import EntityResource, EntityResourceError
from effect.cluster.activation import activate, ActivationOutcome
from effect.cluster.typed import ClusterOwner, ClusterAddress
from effect.cluster.identity import (
    ActivationId,
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
)
from effect.cluster.types import ClusterError
from effect.core.computation import Effect, EffectConstruction, Exit
from effect.core.outcome import Outcome, PrimaryOutcome, FailureReason
from effect.core.shared_environment import SharedEnvironment
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    MemoryPlan,
)
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from effect.scope.shared import SharedScope
from effect.scope.owner import ResourceValue
from effect.runtime.poll import RunContext
from effect.time.duration import UtcMillis
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.rpc.wire import _freeze
from activation import Environment as Inner
from entity_resource import Env as Host


struct Domain(KeyDomain):
    comptime TAG = "entity-resource-open"


@fieldwise_init
struct Stats(Movable):
    var alive: Bool
    var acquired: Int
    var released: Int


@fieldwise_init
struct Live(Movable):
    var stats: SharedSlot[Stats]


comptime ErrorType = EntityResourceError[Int64, ClusterError]


def capacity(error: MemoryError) -> Int64:
    return Int64(error.code)


def target_capacity(error: MemoryError) -> ErrorType:
    return .resource(Int64(error.code))


@fieldwise_init
struct Get(Movable, def(ClusterOwner) -> Effect[Live, Int64, Inner]):
    var construction: EffectConstruction[Int64, Inner]
    var stats: SharedSlot[Stats]

    @staticmethod
    def acquire(stats: SharedSlot[Stats], mut env: Inner) -> Exit[Live, Int64]:
        stats._unsafe_mut_pointer()[].alive = True
        stats._unsafe_mut_pointer()[].acquired += 1
        try:
            return .success(Live(stats.try_clone()))
        except error:
            return .failure(.expected(capacity(error)))

    def __call__(self, owner: ClusterOwner) -> Effect[Live, Int64, Inner]:
        try:
            return .leaf_reason_with_storage[SharedSlot[Stats], Self.acquire](
                self.construction, self.stats.try_clone()
            )
        except error:
            return .construction_refused(self.construction, error^)


@fieldwise_init
struct Put(Movable, def(var Live) -> Effect[NoneType, Int64, Inner]):
    var construction: EffectConstruction[Int64, Inner]

    @staticmethod
    def release(var live: Live) -> NoneType:
        live.stats._unsafe_mut_pointer()[].alive = False
        live.stats._unsafe_mut_pointer()[].released += 1
        return None

    def __call__(self, var live: Live) -> Effect[NoneType, Int64, Inner]:
        return .sync_once_with_storage[Live, Self.release](
            self.construction, live^
        )


@fieldwise_init
struct Now(Movable, def() -> Effect[UtcMillis, Int64, Inner]):
    var construction: EffectConstruction[Int64, Inner]
    var now: UtcMillis

    def __call__(self) -> Effect[UtcMillis, Int64, Inner]:
        return .from_result_once_with_storage(
            self.construction, Outcome[UtcMillis, Int64].success(self.now)
        )


def case_run(stale: Bool) raises:
    var memory = PreparedMemory(4096, 65536)
    var metadata = MemoryPlan(8 * 1024 * 1024)
    var stats = memory.reserve[Stats]().initialize(Stats(False, 0, 0)).share()
    var namespace = KeyNamespace[Domain]("resource", memory)
    var key = StableKey[Domain].new(namespace, UInt64(1), memory)
    var kind: ClusterEntityType
    var name = _freeze("entity".as_bytes(), memory)
    try:
        kind = ClusterEntityType.from_bytes(name^)
    except:
        raise Error("kind")
    var address = ClusterAddress(
        kind^,
        ClusterEntityId.from_stable(key.try_clone()),
        ClusterShardId.from_stable(key.try_clone()),
    )
    var activation = ActivationId.from_stable(key.try_clone())
    var inner = Inner(
        memory.try_clone(), Inner.ActivationStore.prepare(memory, 4096, 4096)
    )
    var selected = EffectConstruction[ClusterError, Inner](
        memory.try_clone(), store_capacity
    )
    var activation_result = activate[Inner](
        selected, address.try_clone(), activation^, UtcMillis(10), UtcMillis(20)
    )._unsafe_run_exit(inner)
    var activated: ActivationOutcome
    try:
        activated = activation_result^.take()
    except:
        raise Error("activate")
    var owner = activated^.take_lease().take_owner()
    var environment: SharedEnvironment[Inner]
    try:
        environment = SharedEnvironment[Inner].new(inner^, memory)
    except:
        raise Error("owned environment")
    var source = EffectConstruction[Int64, Inner](memory.try_clone(), capacity)
    var resource = EntityResource[Live, Int64, Inner].new(
        Get(source.try_clone(), stats.try_clone()),
        Put(source.try_clone()),
        source,
    )
    var target = EffectConstruction[ErrorType, Host](
        memory.try_clone(), target_capacity
    )
    var cleanup = PreparedCleanupConfig[ErrorType].new(
        PreparedCleanupPool[ErrorType].prepare(metadata, 8, 8),
        memory.try_clone(),
    )
    var scope = SharedScope[ErrorType].prepare(memory, 4)
    var plan = resource.plan[Inner, Host, Now](
        target,
        cleanup,
        environment,
        Now(source.try_clone(), UtcMillis(20) if stale else UtcMillis(11)),
    )
    var opened = plan.acquire(scope, owner)
    var host = Host(memory.try_clone())
    var result = opened._unsafe_run_exit(host)
    var refused = False
    var handle: Optional[ResourceValue[Live]] = None
    try:
        handle = result^.take()
    except reason:
        try:
            refused = reason^.take_expected().is_stale_ownership()
        except:
            raise Error("resource result")
    if handle:
        var alive = handle.value().with_value(
            lambda (live: Live) -> Bool: live.stats.value().alive
        )
        assert_true(alive.value())
    assert_equal(refused, stale)
    assert_equal(stats.value().acquired, 1)
    assert_equal(stats.value().released, 0)
    scope.begin_close(PrimaryOutcome[ErrorType].succeeded())
    var context = RunContext()
    while not scope.poll_close(context):
        pass
    assert_equal(stats.value().released, 1)
    assert_true(not stats.value().alive)


def store_capacity(error: MemoryError) -> ClusterError:
    return ClusterError.from_memory(error)


def main() raises:
    case_run(False)
    case_run(True)
