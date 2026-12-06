"""Actual persisted cache construction, memory reuse, invalidation and shutdown."""
from std.testing import assert_true, assert_equal
from std.collections import Array
from max.gpu.host import DeviceContext
from effect.persistence.persisted_cache.runtime import PersistedCache
from effect.persistence.persisted_cache.errors import PersistedCacheError
from effect.persistence.persisted_cache.policy import (
    PersistedCacheMemory,
    PersistedCachePolicy,
    CorruptCacheRecord,
)
from effect.persistence.persistable import Persistable, RecordPolicy
from effect.persistence.version import RecordVersion
from effect.persistence.memory_store.ordinary import MemoryKeyValueStore
from effect.persistence.types import StoreCapacity, MemoryStoreError
from effect.persistence.store import HasKeyValueStore
from effect.cache.policy import CacheCapacity
from effect.cache.shared import SharedValue
from effect.core.computation import Effect, Exit, HasMemory
from effect.core.outcome import PrimaryOutcome
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    RegionKey,
    MemoryError,
    SharedSlot,
)
from effect.runtime.max_cpu import HasMAXTaskProvider, MAXCPUProvider
from effect.runtime.poll import RunContext
from effect.scope.owner import HasScope, ScopeOwner, ScopeFinalization
from effect.time.schedule import HasClock
from effect.time.duration import (
    HasWallClock,
    TestWallClock,
    UtcMillis,
    TimeError,
)
from effect.schema.context import ParseLimits
from effect.data.primary_key import KeyNamespace
from persistable import Value, Domain, Segments, codec
from support import Stats, SelectedClock

comptime CacheError = PersistedCacheError[Value[2], MemoryStoreError, TimeError]
comptime Cache = PersistedCache[
    Value[0], Value[1], Value[2], MemoryStoreError, TimeError, Domain
]


@fieldwise_init
struct Business(HasKeyValueStore, HasMemory, HasWallClock):
    comptime Store = MemoryKeyValueStore
    comptime WallClockType = TestWallClock
    var controls: PreparedMemory
    var store: Self.Store
    var wall: Self.WallClockType
    var stats: SharedSlot[Stats]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def key_value_store(ref self) -> ref[self] Self.Store:
        return self.store

    def wall_clock(ref self) -> ref[self] Self.WallClockType:
        return self.wall


@fieldwise_init
struct Services(HasClock, HasMAXTaskProvider, HasMemory):
    comptime ClockType = SelectedClock
    comptime task_width = 2
    var controls: PreparedMemory
    var business: PreparedMemory
    var store: MemoryKeyValueStore
    var wall: TestWallClock
    var selected_clock: SelectedClock
    var tasks: MAXCPUProvider[2]
    var stats: SharedSlot[Stats]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def clock(ref self) -> ref[self] SelectedClock:
        return self.selected_clock

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.tasks


@fieldwise_init
struct Environment(HasKeyValueStore, HasMemory, HasScope):
    comptime E = SharedValue[CacheError]
    comptime Store = MemoryKeyValueStore
    var controls: PreparedMemory
    var service: PreparedMemory
    var business: PreparedMemory
    var recipes: PreparedMemory
    var owner: ScopeOwner[Self.E]
    var store: Self.Store
    var wall: TestWallClock
    var tasks: MAXCPUProvider[2]
    var stats: SharedSlot[Stats]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def scope(ref self) -> ref[self] ScopeOwner[Self.E]:
        return self.owner

    def key_value_store(ref self) -> ref[self] Self.Store:
        return self.store


def retain_services(environment: Environment) raises MemoryError -> Services:
    return Services(
        environment.service.try_clone(),
        environment.business.try_clone(),
        environment.store.try_clone(),
        environment.wall.try_clone(),
        SelectedClock(environment.stats.try_clone()),
        environment.tasks.try_clone(),
        environment.stats.try_clone(),
    )


def make_business(services: Services) raises MemoryError -> Business:
    return Business(
        services.business.try_clone(),
        services.store.try_clone(),
        services.wall.try_clone(),
        services.stats.try_clone(),
    )


def business(
    number: Int64, mut environment: Business
) -> Exit[Value[1], Value[2]]:
    _ = environment.stats._unsafe_mut_pointer()[].loads.fetch_add(1)
    return .success(Value[1](number + 4))


@fieldwise_init
struct Load(Movable, def(Value[0]) -> Effect[Value[1], Value[2], Business]):
    var recipes: PreparedMemory

    def __call__(self, key: Value[0]) -> Effect[Value[1], Value[2], Business]:
        try:
            var memory = self.recipes.try_clone()
            return .leaf_reason_unclassified[Int64, business](
                key.number, memory
            )
        except error:
            return .refused(error^, None)


def cache_failure(error: CacheError) -> Bool:
    return True


def number(value: Value[1]) -> Int64:
    return value.number


def take[
    A: Movable & Deinitable
](var exit: Exit[A, SharedValue[CacheError]]) raises -> A:
    try:
        return exit^.take()
    except:
        raise Error("persisted cache operation failed")


struct Frames:
    pass


struct ServiceFrames:
    pass


struct BusinessFrames:
    pass


struct RecipeFrames:
    pass


struct CounterFrames:
    pass


def main() raises:
    var plan = MemoryPlan(192 * 1024 * 1024)
    var frames = plan.partition(Partition[Frames](256, 65536))
    var service = plan.partition(Partition[ServiceFrames](256, 65536))
    var business_region = plan.partition(Partition[BusinessFrames](512, 65536))
    var recipes = plan.partition(Partition[RecipeFrames](1024, 65536))
    var counters = plan.partition(Partition[CounterFrames](1, 1024))
    var controls = frames.select(RegionKey[Frames]()).try_clone()
    var recipe_memory = recipes.select(RegionKey[RecipeFrames]()).try_clone()
    var stats = (
        counters.select(RegionKey[CounterFrames]())
        .reserve[Stats]()
        .initialize(Stats())
        .share()
    )
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var tasks = MAXCPUProvider[2](
        contexts^, service.select(RegionKey[ServiceFrames]())
    )
    var store = MemoryKeyValueStore.new(StoreCapacity.unbounded(), controls)
    var env = Environment(
        controls.try_clone(),
        service.select(RegionKey[ServiceFrames]()).try_clone(),
        business_region.select(RegionKey[BusinessFrames]()).try_clone(),
        recipe_memory.try_clone(),
        ScopeOwner[SharedValue[CacheError]](suspending_releases=True),
        store^,
        TestWallClock(controls, UtcMillis(0)),
        tasks^,
        stats.try_clone(),
    )
    var namespace = KeyNamespace[Domain]("cache-runtime", controls)
    var version: RecordVersion
    try:
        version = RecordVersion.new("v1", controls)
    except:
        raise Error("version")
    var definition: Persistable[Value[0], Value[1], Value[2], Domain]
    try:
        definition = Persistable[
            Value[0], Value[1], Value[2], Domain
        ].with_policy(
            namespace^,
            RecordPolicy.new(
                version^, ParseLimits(65536, 32, 1024, 4096, 1024)
            ),
            Segments(controls.try_clone()),
            codec[1](controls),
            codec[2](controls),
            controls,
        )
    except:
        raise Error("definition")
    var selected = PersistedCacheMemory[CacheError].functions(
        None, CacheCapacity.bounded(2), cache_failure
    )
    var policy = PersistedCachePolicy(None, True, CorruptCacheRecord.Reject)
    var installing = Cache.make[
        Services, Business, Environment, Load, retain_services, make_business
    ](
        selected^,
        definition,
        policy,
        Load(recipe_memory.try_clone()),
        recipe_memory,
    )
    assert_equal(stats.value().loads.load(), 0)
    var cache = take(installing._unsafe_run_exit(env))
    var first = take(
        cache.get[Environment](Value[0](7), recipe_memory)._unsafe_run_exit(env)
    )
    assert_equal(first.with_value(number), Int64(11))
    assert_equal(stats.value().loads.load(), 1)
    var cached = take(
        cache.get[Environment](Value[0](7), recipe_memory)._unsafe_run_exit(env)
    )
    assert_true(first.same_value(cached))
    assert_equal(stats.value().loads.load(), 1)
    _ = take(
        cache.invalidate[Environment](
            Value[0](7), recipe_memory
        )._unsafe_run_exit(env)
    )
    var refreshed = take(
        cache.get[Environment](Value[0](7), recipe_memory)._unsafe_run_exit(env)
    )
    assert_equal(refreshed.with_value(number), Int64(11))
    assert_equal(stats.value().loads.load(), 2)
    _ = first^
    _ = cached^
    _ = refreshed^
    _ = take(cache.shutdown[Environment](recipe_memory)._unsafe_run_exit(env))
    var report = ScopeFinalization[SharedValue[CacheError]](
        PrimaryOutcome[SharedValue[CacheError]].succeeded()
    )
    var context = RunContext()
    while not env.owner.poll_close(report, context):
        pass
    _ = report^
