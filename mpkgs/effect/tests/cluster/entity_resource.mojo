"""Dependent plans share the exact activation owner and external scope."""
from std.testing import assert_equal, assert_true
from effect.cluster.entity_resource import EntityResourcePlan
from effect.cluster.typed import (
    ClusterOwner,
    ClusterAddress,
    OwnershipGeneration,
)
from effect.cluster.identity import (
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
    ActivationId,
)
from effect.core.computation import Effect, EffectConstruction, HasMemory, Exit
from effect.core.outcome import Outcome, PrimaryOutcome
from effect.memory.storage import PreparedMemory, MemoryError
from effect.scope.shared import SharedScope
from effect.runtime.poll import RunContext
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.rpc.wire import _freeze


struct Domain(KeyDomain):
    comptime TAG = "entity-resource"


@fieldwise_init
struct Env(HasMemory, Movable):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct Value(Movable):
    var number: Int


@fieldwise_init
struct Make(Movable, def() -> Value):
    def __call__(self) -> Value:
        return Value(7)


@fieldwise_init
struct Map(Movable, def(var Value) -> Value):
    def __call__(self, var value: Value) -> Value:
        return Value(value.number + 1)


def capacity(error: MemoryError) -> Int:
    return error.code


comptime Plan = EntityResourcePlan[Value, Int, Env]


@fieldwise_init
struct Next(Movable, def(var Value) -> Plan):
    var construction: EffectConstruction[Int, Env]

    def __call__(self, var value: Value) -> Plan:
        # A fresh plan description, sharing rather than replacing its owner.
        try:
            return Plan.from_effect(
                Effect[Value, Int, Env].from_result_once_with_storage(
                    self.construction, Outcome[Value, Int].success(value^)
                ),
                self.construction,
            )
        except error:
            return Plan.refused(error^, capacity)


@fieldwise_init
struct Deferred(Movable, def() -> Plan):
    var plan: Plan

    def __call__(self) -> Plan:
        return self.plan.clone_or_refused()


def main() raises:
    var memory = PreparedMemory(2048, 65536)
    var construction = EffectConstruction[Int, Env](
        memory.try_clone(), capacity
    )
    var namespace = KeyNamespace[Domain]("activation", memory)
    var kind: ClusterEntityType
    var name = _freeze("entity".as_bytes(), memory)
    try:
        kind = ClusterEntityType.from_bytes(name^)
    except:
        raise Error("entity type")
    var entity = ClusterEntityId.from_stable(
        StableKey[Domain].new(namespace, UInt64(1), memory)
    )
    var shard = ClusterShardId.from_stable(
        StableKey[Domain].new(namespace, UInt64(2), memory)
    )
    var activation = ActivationId.from_stable(
        StableKey[Domain].new(namespace, UInt64(3), memory)
    )
    var generation: OwnershipGeneration
    try:
        generation = OwnershipGeneration(1)
    except:
        raise Error("generation")
    var owner = ClusterOwner(
        ClusterAddress(kind^, entity^, shard^), activation^, generation
    )
    var scope = SharedScope[Int].prepare(memory, 4)
    var base = Plan.succeed_with(Make(), construction)
    var mapped = base^.map[Value, Map](Map())
    var joined = mapped^.flat_map[Value, Next](Next(construction.try_clone()))
    var plan = Plan.defer(Deferred(joined^), construction)
    var recipe = plan.acquire(scope, owner)
    var env = Env(memory.try_clone())
    var result = recipe._unsafe_run_exit(env)
    var value: Value
    try:
        value = result^.take()
    except:
        raise Error("plan")
    assert_equal(value.number, 8)
    mapped_case(memory, owner)
    assert_true(scope.is_open())
    scope.begin_close(PrimaryOutcome[Int].succeeded())
    var context = RunContext()
    while not scope.poll_close(context):
        pass


from effect.memory.storage import MemoryPlan
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from effect.memory.frames import RunFrames
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.core.outcome import FailureReason, Defect, Refusal, ProviderFailure


@fieldwise_init
struct MappedError(Movable):
    var code: Int


@fieldwise_init
struct ErrorMap(Movable, def(var Int) -> MappedError):
    def __call__(self, var error: Int) -> MappedError:
        return MappedError(error + 100)


def mapped_capacity(error: MemoryError) -> MappedError:
    return MappedError(error.code)


def release_error(primary: PrimaryOutcome[Int]) raises FailureReason[Int]:
    raise FailureReason[Int].expected(83)


@fieldwise_init
struct Register(
    Movable, def(SharedScope[Int], ClusterOwner) -> Effect[Value, Int, Env]
):
    var construction: EffectConstruction[Int, Env]

    @staticmethod
    def acquire(
        capture: Tuple[SharedScope[Int], PreparedMemory], mut env: Env
    ) -> Exit[Value, Int]:
        try:
            capture[0].add_finalizer(capture[1], release_error)
        except reason:
            return .failure(reason^)
        return .success(Value(9))

    def __call__(
        self, scope: SharedScope[Int], owner: ClusterOwner
    ) -> Effect[Value, Int, Env]:
        try:
            return .leaf_reason_with_storage[
                Tuple[SharedScope[Int], PreparedMemory], Self.acquire
            ](
                self.construction,
                (scope.try_clone(), self.construction.memory().try_clone()),
            )
        except error:
            return .construction_refused(self.construction, error^)


def mapped_case(memory: PreparedMemory, owner: ClusterOwner) raises:
    var metadata = MemoryPlan(8 * 1024 * 1024)
    var frames = PreparedMemory(512, 65536)
    var source = EffectConstruction[Int, Env](memory.try_clone(), capacity)
    var target = EffectConstruction[MappedError, Env](
        memory.try_clone(), mapped_capacity
    )
    var source_cleanup = PreparedCleanupConfig[Int].new(
        PreparedCleanupPool[Int].prepare(metadata, 8, 8), frames.try_clone()
    )
    var cleanup = PreparedCleanupConfig[MappedError].new(
        PreparedCleanupPool[MappedError].prepare(metadata, 8, 8),
        frames.try_clone(),
    )
    var scopes = PreparedScopePool[Int].prepare(
        metadata, 2, PreparedScopeLimits(4, 1), memory
    )
    scopes = scopes^.with_cleanup(source_cleanup^)
    var execution = PreparedScopedExecution[Int].try_new(
        scopes, RunFrames(memory.try_clone(), frames.try_clone())
    )
    var parent = SharedScope[MappedError].prepare(memory, 4)
    var plan = Plan.new(Register(source.try_clone()), source)
    var mapped = plan^.map_error[MappedError, ErrorMap](
        source, target, execution, cleanup, ErrorMap()
    )
    var env = Env(memory.try_clone())
    var result = mapped.acquire(parent, owner)._unsafe_run_exit(env)
    var value: Value
    try:
        value = result^.take()
    except:
        raise Error("mapped acquisition")
    assert_equal(value.number, 9)
    parent.begin_close(PrimaryOutcome[MappedError].succeeded())
    var context = RunContext()
    while not parent.poll_close(context):
        pass
    var report = parent._unsafe_take_report()
    assert_equal(report.value().cleanups.count(), 1)
    var cleanup_failure = report.value().cleanups.pop()
    assert_equal(
        cleanup_failure.value().visit(
            lambda (error: MappedError) -> Int: error.code,
            lambda (defect: Defect) -> Int: -1,
            lambda () -> Int: -2,
            lambda (refusal: Refusal) -> Int: -3,
            lambda (provider: ProviderFailure) -> Int: -4,
        ),
        183,
    )
