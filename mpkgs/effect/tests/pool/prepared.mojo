"""Prepared resource ownership uses one application-selected root."""
from effect.pool.resource import (
    Pool,
    PoolLease,
    HasPoolScope,
    acquire,
    release,
    discard,
)
from effect.memory.storage import (
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    MemoryError,
    SharedSlot,
)
from effect.scope.owner import ScopeOwner
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Finalization,
    Refusal,
    ProviderFailure,
    Defect,
    PrimaryOutcome,
    LibraryDefect,
)
from effect.runtime.poll import RunContext
from std.atomic import Atomic
from std.testing import assert_equal, assert_true


struct Resources:
    pass


struct Controls:
    pass


struct Frames:
    pass


struct Recipes:
    pass


struct Counters(Movable):
    var creates: Atomic[Int64]
    var drops: Atomic[Int64]

    def __init__(out self):
        self.creates = Atomic[Int64](0)
        self.drops = Atomic[Int64](0)


@fieldwise_init
struct Resource(Movable):
    var counters: SharedSlot[Counters]
    var number: Int

    def __deinit__(deinit self):
        _ = self.counters._unsafe_mut_pointer()[].drops.fetch_add(1)


@fieldwise_init
struct Env(HasPoolScope):
    comptime E = Int
    var frames: PreparedMemory
    var owner: ScopeOwner[Int]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def scope(ref self) -> ref[self] ScopeOwner[Int]:
        return self.owner


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return reason.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -2

    def defect(self, var reason: Defect) -> Int:
        return reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -3


def map_memory(error: MemoryError) -> Int:
    return error.code


def number(value: Resource) -> Int:
    return value.number


def failing_inspection(value: Resource) raises Defect -> Int:
    raise Defect(73, "inspection defect")


def main() raises:
    var plan = MemoryPlan(131072)
    var controls = plan.partition(Partition[Controls](8, 4096))
    var resources = plan.partition(Partition[Resources](1, 64, bounded=False))
    var frames = plan.partition(Partition[Frames](24, 1024))
    var recipes = plan.partition(Partition[Recipes](16, 1024))
    var counters = (
        controls.select(RegionKey[Controls]())
        .reserve[Counters]()
        .initialize(Counters())
        .share()
    )

    def create(index: Int) raises MemoryError {counters} -> Resource:
        _ = counters._unsafe_mut_pointer()[].creates.fetch_add(1)
        return Resource(counters.try_clone(), 42 + index)

    var pool = Pool[Resource, Int].prepare(
        resources^, controls.select(RegionKey[Controls]()), create
    )
    assert_equal(counters.value().creates.load(), 1)
    var env = Env(
        frames.select(RegionKey[Frames]()).try_clone(), ScopeOwner[Int]()
    )
    var recipe = acquire[Resource, Env, map_memory](
        pool, recipes.select(RegionKey[Recipes]())
    )
    var sealed = plan^.seal()
    assert_equal(pool.active(), 0)
    var first = recipe.run(env, Errors()).take()
    assert_equal(pool.active(), 1)
    assert_equal(first.with_value(number).or_else(-1), 42)
    assert_equal(first.with_checked_value(number), 42)
    var inspection_failed = False
    try:
        _ = first.with_checked_value(failing_inspection)
    except defect:
        assert_equal(defect.code, 73)
        inspection_failed = True
    assert_true(inspection_failed)
    var alias = first.try_clone()
    var failed = False
    try:
        _ = recipe.run(env, Errors()).take()
    except error:
        assert_equal(error, MemoryError.NoSlot)
        failed = True
    assert_true(failed)
    assert_equal(pool.active(), 1)
    var returning = release[Resource, Int, Env, map_memory](
        first, recipes.select(RegionKey[Recipes]())
    )
    assert_true(returning.run(env, Errors()).take().is_clean())
    assert_true(not alias.is_open())
    assert_true(not alias.with_value(number))
    inspection_failed = False
    try:
        _ = alias.with_checked_value(number)
    except defect:
        assert_equal(defect.code, LibraryDefect.PoolLeaseEnded.code())
        inspection_failed = True
    assert_true(inspection_failed)
    assert_equal(pool.active(), 0)
    assert_equal(counters.value().drops.load(), 0)
    var second = recipe.run(env, Errors()).take()
    assert_equal(second.with_value(number).or_else(-1), 42)
    var callback_alias = second.try_clone()

    def reentrant(value: Resource) {callback_alias} -> Int:
        if callback_alias.with_value(number).or_else(-1) != 42:
            return -1
        var status = callback_alias.release()
        if not status.is_pending() or callback_alias.is_open():
            return -2
        # Release invalidated the aliases, but this read still pins the value.
        return value.number

    assert_equal(second.with_value(reentrant).or_else(-1), 42)
    assert_true(not second.is_open())
    assert_true(callback_alias.release().is_clean())
    assert_equal(pool.active(), 0)
    var scoped = recipe.run(env, Errors()).take()
    _ = env.owner.close_exit(PrimaryOutcome[Int].succeeded())
    assert_true(not scoped.is_open())
    assert_equal(pool.active(), 0)
    var retiring_env = Env(
        frames.select(RegionKey[Frames]()).try_clone(), ScopeOwner[Int]()
    )
    var retired = recipe.run(retiring_env, Errors()).take()
    var retiring = discard[Resource, Int, Env, map_memory](
        retired, recipes.select(RegionKey[Recipes]())
    )
    assert_true(retiring.run(retiring_env, Errors()).take().is_clean())
    assert_true(not retired.is_open())
    assert_equal(pool.size(), 0)
    assert_equal(counters.value().drops.load(), 1)
    var retired_refused = False
    try:
        _ = recipe.run(retiring_env, Errors()).take()
    except error:
        assert_equal(error, MemoryError.NoSlot)
        retired_refused = True
    assert_true(retired_refused)
    _ = retiring_env.owner.close_exit(PrimaryOutcome[Int].succeeded())
    var shutdown = pool.shutdown_operation()
    var context = RunContext()
    var terminal = shutdown.poll(context)
    assert_true(Bool(terminal))
    assert_true(pool.is_closed())
    assert_equal(counters.value().drops.load(), 1)
    _ = sealed
    _ = pool
    assert_true(not first.is_open())
    assert_true(not second.is_open())
    _ = counters
    print(
        "prepared pool: physical refusal, scoped invalidation, shutdown passed"
    )
