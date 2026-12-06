"""Protected shutdown settles accepted claims before parent interruption."""
from prepared import (
    Resources,
    Controls,
    Frames,
    Recipes,
    Counters,
    Resource,
    Env,
    Errors,
    map_memory,
)
from effect.pool.resource import Pool, PoolEndStatus, acquire, shutdown
from effect.runtime.async_run import EffectOperation
from effect.memory.storage import MemoryPlan, Partition, RegionKey, MemoryError
from effect.scope.owner import ScopeOwner
from effect.core.outcome import PrimaryOutcome
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def main() raises:
    var plan = MemoryPlan(262144)
    var controls = plan.partition(Partition[Controls](8, 4096))
    var resources = plan.partition(Partition[Resources](1, 64))
    var cold_resources = plan.partition(Partition[Resources](1, 64))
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
        return Resource(counters.try_clone(), index)

    var pool = Pool[Resource, Int].prepare(
        resources^, controls.select(RegionKey[Controls]()), create
    )
    var cold_pool = Pool[Resource, Int].prepare(
        cold_resources^, controls.select(RegionKey[Controls]()), create
    )
    var claim = acquire[Resource, Env, map_memory](
        pool, recipes.select(RegionKey[Recipes]())
    )
    var env = Env(
        frames.select(RegionKey[Frames]()).try_clone(), ScopeOwner[Int]()
    )
    var lease = claim.run(env, Errors()).take()
    var ending = shutdown[Resource, Int, Env, map_memory](
        pool, recipes.select(RegionKey[Recipes]())
    )
    var operation = EffectOperation[PoolEndStatus, Env, Errors](
        ending^, env^, Errors()
    )
    var context = RunContext()
    assert_true(not operation.poll(context))
    assert_equal(context.mask_depth, 0)
    assert_true(pool.is_closed())
    context.request_cancel()
    assert_true(not operation.poll(context))
    assert_equal(context.mask_depth, 0)
    assert_true(lease.is_open())
    assert_equal(counters.value().drops.load(), 0)
    _ = operation.environment.owner.close_exit(
        PrimaryOutcome[Int].interrupted()
    )
    assert_true(not lease.is_open())
    var ready = operation.poll(context)
    assert_true(Bool(ready))
    var completed = ready.take()
    var status = completed^.take()
    assert_true(status.is_clean())
    assert_equal(counters.value().drops.load(), 1)
    assert_equal(pool.active(), 0)
    assert_equal(context.mask_depth, 0)
    var cold_shutdown = shutdown[Resource, Int, Env, map_memory](
        cold_pool, recipes.select(RegionKey[Recipes]())
    )
    var cold_env = Env(
        frames.select(RegionKey[Frames]()).try_clone(), ScopeOwner[Int]()
    )
    var cold = EffectOperation[PoolEndStatus, Env, Errors](
        cold_shutdown^, cold_env^, Errors()
    )
    var cancelled = RunContext()
    cancelled.request_cancel()
    var refused = cold.poll(cancelled)
    assert_true(Bool(refused))
    var denied = refused.take()
    var denied_code = 0
    try:
        _ = denied^.take()
    except interrupted:
        denied_code = interrupted
    assert_equal(denied_code, -1)
    assert_true(not cold_pool.is_closed())
    assert_equal(counters.value().drops.load(), 1)
    cold_pool.begin_shutdown()
    assert_equal(counters.value().drops.load(), 2)
    var sealed = plan^.seal()
    _ = sealed
    _ = counters
    print(
        "pool protection: accepted shutdown settles, pre-cancelled run stays"
        " cold"
    )
