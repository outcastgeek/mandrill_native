"""A cancelled ensure observer leaves autonomous owning population installed."""
from native_lifecycle import prepare_policy, Stats, Resource
from prepared import map_memory
from effect.pool.resource import Pool
from effect.pool.population import EnsureSizeOperation, ensure_size
from effect.core.computation import Exit, Effect, HasMemory, _GraphState
from effect.core.outcome import (
    PrimaryOutcome,
    ProviderFailure,
    Refusal,
    Defect,
    Finalization,
)
from effect.memory.storage import (
    MemoryError,
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    SharedSlot,
)
from effect.runtime.max_cpu import MAXCPUProvider
from effect.runtime.poll import RunContext
from effect.runtime.wake import _schedule_resume
from max.gpu.host import DeviceContext
from std.builtin._coroutine import _suspend_async
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_true
from std.time import monotonic


struct Controls:
    pass


struct Recipes:
    pass


struct Resources:
    pass


__async def drive(
    mut operation: EnsureSizeOperation[Resource, Int], mut context: RunContext
) raises -> Exit[NoneType, Int]:
    while True:
        var ready = operation.poll(context)
        if ready:
            return ready.take()
        _suspend_async(_schedule_resume)


@fieldwise_init
struct Env(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


__async def drive_recipe(
    recipe: Effect[NoneType, Int, Env], mut env: Env, mut context: RunContext
) raises -> Exit[NoneType, Int]:
    var state = _GraphState[NoneType, Int, Env]()
    while True:
        var ready = state._unsafe_poll(recipe, env, context)
        if ready:
            return ready.take()
        _suspend_async(_schedule_resume)


__async def entered(stats: SharedSlot[Stats]) raises -> Bool:
    var deadline = monotonic() + 5_000_000_000
    while stats.value().creates.load() < 2 and monotonic() < deadline:
        _suspend_async(_schedule_resume)
    var ready = stats.value().creates.load() == 2
    if not ready:
        stats._unsafe_mut_pointer()[].allow_create.store(1)
        stats._unsafe_mut_pointer()[].allow_dispose.store(1)
    return ready


__async def release(stats: SharedSlot[Stats]) raises -> NoneType:
    _suspend_async(_schedule_resume)
    stats._unsafe_mut_pointer()[].allow_create.store(1)
    return None


def is_provider(var primary: PrimaryOutcome[Int]) -> Bool:
    return primary^.fold(
        lambda () -> Bool: False,
        lambda (var error: Int) -> Bool: False,
        lambda (var error: Defect) -> Bool: False,
        lambda () -> Bool: False,
        lambda (var error: Refusal) -> Bool: False,
        lambda (error: ProviderFailure) -> Bool: True,
    )


def exercise[closing: Bool, rejecting: Bool = False]() raises:
    var plan = MemoryPlan(8 * 1024 * 1024)
    var controls = plan.partition(Partition[Controls](320, 16384))
    var recipes = plan.partition(Partition[Recipes](128, 4096))
    var resources = plan.partition(Partition[Resources](4, 1024))
    ref memory = controls.select(RegionKey[Controls]())
    ref construction = recipes.select(RegionKey[Recipes]())
    ref physical = resources.select(RegionKey[Resources]())
    var stats = memory.reserve[Stats]().initialize(Stats()).share()
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var provider = MAXCPUProvider[2](
        contexts^, memory, submission_budget=0 if rejecting else -1
    )
    var policy = prepare_policy(memory, construction, stats, provider^, -1)
    var pool = Pool[Resource, Int]._prepare_dynamic_policy(
        physical, memory, policy^
    )
    pool._configure_capacity(2)
    comptime if rejecting:
        var context = RunContext()
        var operation = EnsureSizeOperation[Resource, Int](pool.try_clone(), 2)
        var task = create_raising_task(drive(operation, context))
        var result = task^.wait()
        var primary_provider = False
        var cleanup_count = 0
        try:
            _ = result^.take()
        except reason:
            try:
                primary_provider = is_provider(reason^.into_primary())
            except compound:
                var primary, cleanups = compound^._take_parts()
                primary_provider = is_provider(primary^)
                cleanup_count = cleanups.count()
        assert_true(primary_provider)
        assert_equal(cleanup_count, 1)
        assert_equal(stats.value().creates.load(), 0)
        assert_equal(pool.size(), 0)
        assert_equal(pool._unsafe_state.value().creating, 0)
        _ = operation^
        _ = pool^
        _ = stats^
        _ = context^
        assert_equal(memory.usage().active, 0)
        assert_equal(construction.usage().active, 0)
        assert_equal(physical.usage().active, 0)
        print(
            "both committed population rows settle genuine provider refusal and"
            " preserve both failure channels without entering create: PASS"
        )
        return
    var observer = RunContext()
    var first = EnsureSizeOperation[Resource, Int](pool.try_clone(), 2)
    var initial = first.poll(observer)
    assert_true(not initial)
    observer.request_cancel()
    var cancelled = first.poll(observer)
    assert_true(Bool(cancelled))
    var interrupted = False
    try:
        _ = cancelled.take().take()
    except reason:
        interrupted = reason.is_interrupted()
    assert_true(interrupted)
    _ = first^
    var context = RunContext()
    comptime if closing:
        var wait_entered = create_raising_task(entered(stats))
        var both_entered = wait_entered^.wait()
        pool.begin_shutdown()
        stats._unsafe_mut_pointer()[].allow_dispose.store(1)
        var releasing = create_raising_task(release(stats))
        _ = pool^
        _ = releasing^.wait()
        assert_true(both_entered)
        assert_equal(stats.value().creates.load(), 2)
        assert_equal(stats.value().disposes.load(), 2)
        assert_equal(stats.value().drops.load(), 2)
    else:
        stats._unsafe_mut_pointer()[].allow_create.store(1)
        var recipe = ensure_size[Resource, Int, Env, map_memory](
            pool, 2, construction
        )
        var env = Env(memory.try_clone())
        var task = create_raising_task(drive_recipe(recipe, env, context))
        var result = task^.wait()
        assert_true(result.is_success())
        _ = result^
        assert_equal(pool.size(), 2)
        assert_equal(pool._idle_count(), 2)
        assert_equal(stats.value().creates.load(), 2)
        assert_equal(stats.value().drops.load(), 0)
        var over_limit = ensure_size[Resource, Int, Env, map_memory](
            pool, 3, construction
        )
        var over_task = create_raising_task(
            drive_recipe(over_limit, env, context)
        )
        var over_result = over_task^.wait()
        assert_true(over_result.is_failure())
        var over_refused = False
        try:
            _ = over_result^.take()
        except reason:
            over_refused = reason.visit[Bool](
                lambda (e: Int) -> Bool: False,
                lambda (r: Refusal) -> Bool: r.code
                == MemoryError.CapacityExceeded
                and r.requested_bytes == 3
                and r.available_bytes == 2,
                lambda () -> Bool: False,
                lambda (p: ProviderFailure) -> Bool: False,
                lambda (d: Defect) -> Bool: False,
                lambda (f: Finalization[Int]) -> Bool: False,
            )
        assert_true(over_refused)
        _ = over_limit^
        stats._unsafe_mut_pointer()[].allow_dispose.store(1)
        _ = recipe^
        _ = env^
        _ = pool^
        assert_equal(stats.value().disposes.load(), 2)
        assert_equal(stats.value().drops.load(), 2)
    _ = stats^
    _ = observer^
    _ = context^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)
    assert_equal(physical.usage().active, 0)
    comptime if closing:
        print(
            "pool close retains accepted pending creation through actual"
            " rejected-T disposal without worker self-join: PASS"
        )
    else:
        print(
            "cold ensure_size Effect reuses accepted population after observer"
            " cancellation and installs owned idle entries: PASS"
        )


def main() raises:
    exercise[False]()
    exercise[True]()
    exercise[False, True]()
