"""Cancellation and shutdown preserve accepted resource ownership."""
from prepared import (
    Resources,
    Controls,
    Frames,
    Recipes,
    Counters,
    Resource,
    Env,
    Errors,
    number,
    map_memory,
)
from effect.pool.resource import (
    Pool,
    PoolLease,
    PoolEndStatus,
    acquire,
    shutdown as shutdown_effect,
)
from effect.runtime.async_run import EffectOperation
from effect.memory.storage import MemoryPlan, Partition, RegionKey, MemoryError
from effect.scope.owner import ScopeOwner
from effect.core.outcome import PrimaryOutcome, LibraryDefect
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def main() raises:
    var plan = MemoryPlan(262144)
    var controls = plan.partition(Partition[Controls](12, 4096))
    var resources = plan.partition(Partition[Resources](1, 64, bounded=False))
    var abandoned_resources = plan.partition(
        Partition[Resources](1, 64, bounded=False)
    )
    var frames = plan.partition(Partition[Frames](24, 1024))
    var tiny_frames = plan.partition(Partition[Frames](4, 1024))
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
    var abandoned_pool = Pool[Resource, Int].prepare(
        abandoned_resources^, controls.select(RegionKey[Controls]()), create
    )
    var cold = acquire[Resource, Env, map_memory](
        pool, recipes.select(RegionKey[Recipes]())
    )
    var cancelled_env = Env(
        frames.select(RegionKey[Frames]()).try_clone(), ScopeOwner[Int]()
    )
    var operation = EffectOperation[PoolLease[Resource, Int], Env, Errors](
        cold^, cancelled_env^, Errors()
    )
    var cancelled = RunContext()
    cancelled.request_cancel()
    var polled = operation.poll(cancelled)
    assert_true(Bool(polled))
    var terminal = polled.take()
    var cancelled_code = 0
    try:
        _ = terminal^.take()
    except code:
        cancelled_code = code
    assert_equal(cancelled_code, -1)
    assert_equal(pool.active(), 0)
    _ = operation^
    var env = Env(
        frames.select(RegionKey[Frames]()).try_clone(), ScopeOwner[Int]()
    )
    var tiny = Env(
        tiny_frames.select(RegionKey[Frames]()).try_clone(), ScopeOwner[Int]()
    )
    var recipe = acquire[Resource, Env, map_memory](
        pool, recipes.select(RegionKey[Recipes]())
    )
    var admission_failed = False
    try:
        _ = recipe.run(tiny, Errors()).take()
    except code:
        assert_equal(code, MemoryError.NoSlot)
        admission_failed = True
    assert_true(admission_failed)
    assert_equal(pool.active(), 0)
    assert_equal(tiny.frames.usage().active, 0)
    var held = recipe.run(env, Errors()).take()
    var retained = held.try_clone()
    var shutdown = pool.shutdown_operation()
    var context = RunContext()
    assert_true(not shutdown.poll(context))
    assert_true(pool.is_closed())
    assert_true(not pool.shutdown_settled())
    assert_equal(retained.with_value(number).or_else(-1), 42)
    assert_equal(counters.value().drops.load(), 0)
    var closed_failed = False
    try:
        _ = recipe.run(env, Errors()).take()
    except code:
        assert_equal(code, LibraryDefect.PoolClosed.code())
        closed_failed = True
    assert_true(closed_failed)
    context.request_cancel()
    assert_true(not shutdown.poll(context))
    var scope_exit = env.owner.close_exit(PrimaryOutcome[Int].interrupted())
    var primary: PrimaryOutcome[Int]
    try:
        primary = scope_exit^.take()
    except reason:
        raise Error("unexpected pool scope cleanup failure")
    assert_true(primary.is_interrupted())
    assert_true(not retained.is_open())
    assert_equal(pool.active(), 0)
    assert_equal(counters.value().drops.load(), 1)
    var observed = shutdown.poll(context)
    assert_true(Bool(observed))
    var settled = observed.take()
    var status: PoolEndStatus
    try:
        status = settled^.take()
    except reason:
        raise Error("unexpected prepared shutdown failure")
    assert_true(status.is_clean())
    assert_true(not shutdown.poll(context))
    var abandoned_recipe = acquire[Resource, Env, map_memory](
        abandoned_pool, recipes.select(RegionKey[Recipes]())
    )
    var abandoned_env = Env(
        frames.select(RegionKey[Frames]()).try_clone(), ScopeOwner[Int]()
    )
    var abandoned_lease = abandoned_recipe.run(abandoned_env, Errors()).take()
    assert_true(abandoned_lease.is_open())
    _ = abandoned_env^
    assert_true(not abandoned_lease.is_open())
    assert_equal(abandoned_pool.active(), 0)
    var end_recipe = shutdown_effect[Resource, Int, Env, map_memory](
        abandoned_pool, recipes.select(RegionKey[Recipes]())
    )
    var end_env = Env(
        frames.select(RegionKey[Frames]()).try_clone(), ScopeOwner[Int]()
    )
    assert_true(end_recipe.run(end_env, Errors()).take().is_clean())
    assert_equal(counters.value().drops.load(), 2)
    var sealed = plan^.seal()
    _ = sealed^
    _ = pool^
    _ = abandoned_pool^
    assert_true(not held.is_open())
    assert_true(not retained.with_value(number))
    _ = counters
    print(
        "pool cancellation: preflight rollback, accepted shutdown, abandonment"
        " passed"
    )
