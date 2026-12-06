"""Compile-only consumer of real activation ownership and singleton cleanup."""
from std.testing import assert_true
from effect.cluster.singleton import (
    ClusterSingleton,
    SingletonError,
    SingletonOutcome,
)
from effect.cluster.activation import HasClusterActivationStore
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
from effect.core.identity import _ErasedIdentity
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.memory.storage import PreparedMemory, MemoryError
from effect.rpc.wire import _freeze
from effect.time.duration import (
    HasWallClock,
    TestWallClock,
    UtcMillis,
    TimeError,
)


struct App(KeyDomain):
    comptime TAG = "singleton"


@fieldwise_init
struct BodyError(Movable):
    var code: Int


@fieldwise_init
struct Environment(HasClusterActivationStore, HasMemory, HasWallClock):
    comptime ActivationStore = PreparedClusterStore[EncodedBytes, 2, 1]
    comptime WallClockType = TestWallClock
    var controls: PreparedMemory
    var store: Self.ActivationStore
    var clock: TestWallClock

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def cluster_activation_store(ref self) -> ref[self] Self.ActivationStore:
        return self.store

    def wall_clock(ref self) -> ref[self] TestWallClock:
        return self.clock


comptime ErrorType = SingletonError[BodyError, ClusterError, TimeError]


def capacity(error: MemoryError) -> ErrorType:
    return .body(BodyError(error.code))


def body_capacity(error: MemoryError) -> BodyError:
    return BodyError(error.code)


def answer(var owner: ClusterOwner) -> Int:
    return Int(owner.generation.value())


@fieldwise_init
struct Body(Movable, def(ClusterOwner) -> Effect[Int, BodyError, Environment]):
    var construction: EffectConstruction[BodyError, Environment]

    def __call__(
        self, owner: ClusterOwner
    ) -> Effect[Int, BodyError, Environment]:
        try:
            return .sync_once_with_storage[ClusterOwner, answer](
                self.construction, owner.try_clone()
            )
        except error:
            return .construction_refused(self.construction, error^)


@fieldwise_init
struct RejectBody(
    Movable, def(ClusterOwner) -> Effect[Int, BodyError, Environment]
):
    var construction: EffectConstruction[BodyError, Environment]

    def __call__(
        self, owner: ClusterOwner
    ) -> Effect[Int, BodyError, Environment]:
        from effect.core.outcome import Outcome

        return .from_result_once_with_storage(
            self.construction, Outcome[Int, BodyError].failure(BodyError(42))
        )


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
    var env = Environment(
        memory.try_clone(),
        Environment.ActivationStore.prepare(memory, 4096, 4096),
        TestWallClock(memory, UtcMillis(10)),
    )
    var selected = EffectConstruction[ErrorType, Environment](
        memory.try_clone(), capacity
    )
    var body_selected = EffectConstruction[BodyError, Environment](
        memory.try_clone(), body_capacity
    )
    var singleton = ClusterSingleton.new(address^)
    var program = singleton.run[Int, BodyError, Environment, Body](
        ActivationId.from_stable(key.try_clone()),
        UtcMillis(20),
        Body(body_selected.try_clone()),
        selected,
    )
    var outcome = program._unsafe_run_exit(env)
    var result: SingletonOutcome[Int]
    try:
        result = outcome^.take()
    except:
        raise Error("singleton")
    assert_true(result.is_ran())
    from effect.cluster.activation_table import ActivationStatus as RawStatus

    var first: Optional[RawStatus[_ErasedIdentity]]
    var first_address = singleton.address.try_clone()._erase()
    try:
        first = env.store.activation_inspect_now(first_address)
    except:
        raise Error("first inspection")
    assert_true(first.value().phase.is_passivated())

    var failed = singleton.run[Int, BodyError, Environment, RejectBody](
        ActivationId.from_stable(key.try_clone()),
        UtcMillis(20),
        RejectBody(body_selected.try_clone()),
        selected,
    )
    var failed_exit = failed._unsafe_run_exit(env)
    var failed_body = False
    try:
        _ = failed_exit^.take()
    except reason:
        failed_body = reason.is_expected()
    assert_true(failed_body)
    var second: Optional[RawStatus[_ErasedIdentity]]
    var second_address = singleton.address.try_clone()._erase()
    try:
        second = env.store.activation_inspect_now(second_address)
    except:
        raise Error("second inspection")
    assert_true(second.value().phase.is_abandoned())

    var held_address = singleton.address.try_clone()._erase()
    var held_activation = effect_activation(key.try_clone())
    try:
        _ = env.store.activate_now(held_address, held_activation, 10, 20)
    except:
        raise Error("hold activation")
    var busy_program = singleton.run[Int, BodyError, Environment, Body](
        ActivationId.from_stable(key.try_clone()),
        UtcMillis(20),
        Body(body_selected^),
        selected,
    )
    var busy_exit = busy_program._unsafe_run_exit(env)
    var busy_result: SingletonOutcome[Int]
    try:
        busy_result = busy_exit^.take()
    except:
        raise Error("busy singleton")
    assert_true(not busy_result.is_ran())


def effect_activation(var key: StableKey[App]) -> _ErasedIdentity:
    return _ErasedIdentity.from_stable[ActivationId.RoleType, 26](
        ActivationId.from_stable(key^)
    )
