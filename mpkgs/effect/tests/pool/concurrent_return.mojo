"""A release observer joins disposal before reporting returned capacity."""
from prepared import (
    Resources,
    Controls,
    Frames,
    Recipes,
    Env,
    Errors,
    map_memory,
)
from effect.pool.resource import Pool, PoolLease, acquire
from effect.memory.storage import (
    MemoryPlan,
    Partition,
    RegionKey,
    MemoryError,
    SharedSlot,
)
from effect.scope.owner import ScopeOwner
from effect.core.outcome import PrimaryOutcome
from effect.runtime.poll import RunContext
from std.atomic import Atomic
from std.runtime._asyncrt import create_raising_task
from std.time import sleep, perf_counter
from std.testing import assert_equal, assert_true


struct Gate(Movable):
    var started: Atomic[Int64]
    var proceed: Atomic[Int64]
    var drops: Atomic[Int64]

    def __init__(out self):
        self.started = Atomic[Int64](0)
        self.proceed = Atomic[Int64](0)
        self.drops = Atomic[Int64](0)


@fieldwise_init
struct BlockedDrop(Movable):
    var gate: SharedSlot[Gate]

    def __deinit__(deinit self):
        var state = self.gate._unsafe_mut_pointer()
        state[].started.store(1)
        while state[].proceed.load() == 0:
            sleep(0.0001)
        _ = state[].drops.fetch_add(1)
        _ = self.gate


__async def startup() raises -> Int:
    return 0


__async def return_resource(
    mut frame: Optional[PoolLease[BlockedDrop, Int]]
) raises -> Int:
    var claim = frame.take()
    _ = claim.release()
    return 1


def main() raises:
    var plan = MemoryPlan(131072)
    var controls = plan.partition(Partition[Controls](4, 4096))
    var resources = plan.partition(Partition[Resources](1, 64))
    var frames = plan.partition(Partition[Frames](16, 1024))
    var recipes = plan.partition(Partition[Recipes](4, 1024))
    var gate = (
        controls.select(RegionKey[Controls]())
        .reserve[Gate]()
        .initialize(Gate())
        .share()
    )

    def create(index: Int) raises MemoryError {gate} -> BlockedDrop:
        return BlockedDrop(gate.try_clone())

    var pool = Pool[BlockedDrop, Int].prepare(
        resources^, controls.select(RegionKey[Controls]()), create
    )
    var recipe = acquire[BlockedDrop, Env, map_memory](
        pool, recipes.select(RegionKey[Recipes]())
    )
    var env = Env(
        frames.select(RegionKey[Frames]()).try_clone(), ScopeOwner[Int]()
    )
    var lease = recipe.run(env, Errors()).take()
    var alias = lease.try_clone()
    var closing = pool.shutdown_operation()
    var observer = pool.shutdown_operation()
    var context = RunContext()
    assert_true(not closing.poll(context))
    var release_observer = alias.release_operation()
    var frame = Optional(lease^)
    var warmed = create_raising_task(startup())
    var worker = create_raising_task(return_resource(frame))
    var state = gate._unsafe_mut_pointer()
    var deadline = perf_counter() + 5.0
    while state[].started.load() == 0 and perf_counter() < deadline:
        sleep(0.0001)
    var actually_started = state[].started.load()
    var remained_pending = not observer.poll(context)
    var active_before = pool.active()
    var invalidated_before = not alias.is_open()
    var release_pending = not release_observer.poll(context)
    state[].proceed.store(1)
    var task_failed = False
    var returned_by_worker = 0
    try:
        returned_by_worker = worker^.wait()
    except error:
        task_failed = True
    try:
        _ = warmed^.wait()
    except error:
        task_failed = True
    _ = frame
    var active_after = pool.active()
    var returned = Bool(release_observer.poll(context))
    assert_true(not task_failed)
    assert_equal(returned_by_worker, 1)
    assert_equal(actually_started, 1)
    assert_true(remained_pending)
    assert_equal(active_before, 1)
    assert_true(invalidated_before)
    assert_true(release_pending)
    assert_true(returned)
    assert_equal(active_after, 0)
    assert_equal(state[].drops.load(), 1)
    assert_true(Bool(closing.poll(context)))
    assert_true(Bool(observer.poll(context)))
    _ = env.owner.close_exit(PrimaryOutcome[Int].succeeded())
    _ = gate
    print(
        "pool return: invalidation precedes disposal, observers join settlement"
    )
