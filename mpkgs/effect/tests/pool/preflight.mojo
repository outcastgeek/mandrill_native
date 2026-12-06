"""Cleanup/control refusal precedes resource transfer or factory execution."""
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
from effect.pool.resource import Pool, acquire
from effect.memory.storage import MemoryPlan, Partition, RegionKey, MemoryError
from effect.scope.owner import ScopeOwner
from effect.core.outcome import PrimaryOutcome
from std.testing import assert_equal, assert_true


def main() raises:
    var plan = MemoryPlan(131072)
    var counters_region = plan.partition(Partition[Controls](1, 1024))
    var empty = plan.partition(Partition[Controls](0, 4096))
    var refused_resources = plan.partition(Partition[Resources](1, 64))
    var resources = plan.partition(Partition[Resources](1, 64))
    var controls = plan.partition(Partition[Controls](4, 4096, owner_limit=3))
    var frames = plan.partition(Partition[Frames](24, 1024))
    var recipes = plan.partition(Partition[Recipes](8, 1024))
    var counters = (
        counters_region.select(RegionKey[Controls]())
        .reserve[Counters]()
        .initialize(Counters())
        .share()
    )

    def create(index: Int) raises MemoryError {counters} -> Resource:
        _ = counters._unsafe_mut_pointer()[].creates.fetch_add(1)
        return Resource(counters.try_clone(), index)

    var refused = False
    try:
        _ = Pool[Resource, Int].prepare(
            refused_resources^, empty.select(RegionKey[Controls]()), create
        )
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        refused = True
    assert_true(refused)
    assert_equal(counters.value().creates.load(), 0)
    var pool = Pool[Resource, Int].prepare(
        resources^, controls.select(RegionKey[Controls]()), create
    )
    assert_equal(counters.value().creates.load(), 1)
    var recipe = acquire[Resource, Env, map_memory](
        pool, recipes.select(RegionKey[Recipes]())
    )
    # Controls: region owner + pool owner + recipe capture exhaust the three
    # real counted handles. Runtime lease retention must refuse before checkout.
    var env = Env(
        frames.select(RegionKey[Frames]()).try_clone(), ScopeOwner[Int]()
    )
    var owner_failed = False
    try:
        _ = recipe.run(env, Errors()).take()
    except code:
        assert_equal(code, MemoryError.OwnerLimit)
        owner_failed = True
    assert_true(owner_failed)
    assert_equal(pool.active(), 0)
    assert_equal(env.frames.usage().active, 0)
    assert_equal(counters.value().creates.load(), 1)
    assert_equal(counters.value().drops.load(), 0)
    _ = env.owner.close_exit(PrimaryOutcome[Int].succeeded())
    _ = recipe^
    pool.begin_shutdown()
    assert_true(pool.shutdown_settled())
    assert_equal(counters.value().drops.load(), 1)
    _ = controls
    var sealed = plan^.seal()
    _ = sealed
    _ = counters
    print(
        "pool preflight: control reservation and owner refusal precede"
        " publication"
    )
