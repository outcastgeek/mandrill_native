"""Independent cache observations own cancellation and normal shutdown joins."""
from std.testing import assert_equal, assert_true
from std.utils.lock import BlockingScopedLock
from effect.core.computation import Effect, _GraphState
from effect.core.outcome import Outcome, FailureReason
from effect.memory.storage import MemoryPlan
from effect.runtime.poll import RunContext
from effect.cache.runtime import Cache, Entry, Diagnostic
from effect.cache.prepared import (
    CacheKey,
    PreparedCacheCapacity,
    PreparedCacheStorage,
)
from effect.cache.construction import (
    make_prepared_independent,
    prepared_loader_demand_for,
)
from effect.cache.policy import CacheCapacity, CacheAdmission
from effect.cache.errors import PreparedCacheRefusals
from effect.cache.shared import SharedValue
from effect.pool.resource import PoolEndStatus
from support import (
    Services,
    Business,
    Environment,
    RefusalCapture,
    memory_refusal,
    active_refusal,
    retain_services,
    make_business,
    make_environment,
    load_number,
    run,
    success,
    close_scope,
)


def number(value: Int) -> Int:
    return value


def active_error() -> Int:
    return 71


def independent_cache(
    plan: MemoryPlan, mut environment: Environment, protected_load: Bool = False
) raises -> Cache[Int, Int, Int]:
    var construction = environment.recipes.try_clone()
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()

    def loader(
        var key: CacheKey[Int],
    ) {var recipes^, var stats^, protected_load} -> Effect[Int, Int, Business]:
        var loading = load_number(key.value(), recipes, stats)
        if protected_load:
            try:
                var selected = recipes.try_clone()
                return loading^.uninterruptible(selected)
            except error:
                return Effect[Int, Int, Business].refused(error^)
        return loading^

    var demand = prepared_loader_demand_for[
        Int, Int, Int, Services, Business, type_of(loader), make_business
    ]()
    var capacity = PreparedCacheCapacity(
        CacheCapacity.no_retention(), 1, 2, 2, 2, 2, 2, 1, 2, 4, 2, 0
    )
    var storage = PreparedCacheStorage[
        Int, Int, Int, Entry[Int, Int, Int], Diagnostic[Int, Int, Int]
    ].prepare(plan, capacity, demand)
    var refusals = PreparedCacheRefusals[Int].captured[
        RefusalCapture, memory_refusal, active_refusal
    ](
        RefusalCapture(
            SharedValue[Int].prepare(environment.frames, 1003),
            SharedValue[Int].prepare(environment.frames, 71),
            environment.stats.try_clone(),
        ),
        construction,
    )
    var installing = make_prepared_independent[
        Int,
        Int,
        Int,
        Services,
        Business,
        Environment,
        type_of(loader),
        retain_services,
        make_business,
    ](
        CacheAdmission[Int].bounded(1, active_error),
        storage^,
        refusals^,
        loader^,
        construction,
    )
    return success(run(installing, environment))


def observer_loss_joins() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = independent_cache(plan, environment)
    var key: CacheKey[Int]
    try:
        key = cache.prepare_key(3)
    except preserved:
        raise Error("independent key admission failed")
    var recipe = cache.get_prepared[Environment](key^, construction)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var state = _GraphState[SharedValue[Int], SharedValue[Int], Environment]()
    var context = RunContext()
    while environment.stats.value().loads.load() == 0:
        var pending = state._unsafe_poll(recipe, environment, context)
        assert_true(not pending)
    var inner = cache._unsafe_inner._unsafe_mut_pointer()
    var accepted = inner[].state.active.get(0).try_clone()
    assert_equal(environment.stats.value().factories.load(), 1)
    assert_true(not accepted.value().cancellation.is_requested())
    # Destroy the real pending observation. Its loss path must join the native
    # owner before returning, rather than leave cancellation to later shutdown.
    _ = state^
    assert_true(accepted.value().cancellation.is_requested())
    var entry = accepted._unsafe_mut_pointer()
    with BlockingScopedLock(entry[].gate):
        assert_true(Bool(entry[].state.outcome))
        assert_true(entry[].state.outcome.value().is_failure())
        assert_true(not entry[].load)
        assert_true(not entry[].load_checked_out)
    _ = accepted^
    var report = close_scope(environment)
    assert_true(not report.has_failures())


def normal_shutdown_waits_without_cancel() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = independent_cache(plan, environment)
    var key: CacheKey[Int]
    try:
        key = cache.prepare_key(4)
    except preserved:
        raise Error("independent key admission failed")
    var recipe = cache.get_prepared[Environment](key^, construction)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var state = _GraphState[SharedValue[Int], SharedValue[Int], Environment]()
    var context = RunContext()
    while environment.stats.value().loads.load() == 0:
        var pending = state._unsafe_poll(recipe, environment, context)
        assert_true(not pending)
    var accepted = cache._unsafe_inner.value().state.active.get(0).try_clone()
    var closing = cache.shutdown[Environment](construction)
    var closing_state = _GraphState[
        PoolEndStatus, SharedValue[Int], Environment
    ]()
    var closing_context = RunContext()
    while not cache.is_closed():
        var pending = closing_state._unsafe_poll(
            closing, environment, closing_context
        )
        assert_true(not pending)
    var waiting = closing_state._unsafe_poll(
        closing, environment, closing_context
    )
    assert_true(not waiting)
    assert_true(not accepted.value().cancellation.is_requested())
    assert_equal(environment.stats.value().interrupts.load(), 0)
    assert_equal(environment.stats.value().loads.load(), 1)
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    var result: Optional[
        Outcome[SharedValue[Int], FailureReason[SharedValue[Int]]]
    ] = None
    while not result:
        result = state._unsafe_poll(recipe, environment, context)
    var value = success(result.take())
    assert_equal(value.with_value(number), 40)
    var closed: Optional[
        Outcome[PoolEndStatus, FailureReason[SharedValue[Int]]]
    ] = None
    while not closed:
        closed = closing_state._unsafe_poll(
            closing, environment, closing_context
        )
    _ = success(closed.take())
    assert_equal(environment.stats.value().interrupts.load(), 0)
    assert_true(not accepted.value().cancellation.is_requested())
    var entry = accepted._unsafe_mut_pointer()
    with BlockingScopedLock(entry[].gate):
        assert_true(not entry[].load)
        assert_true(not entry[].load_checked_out)
    var report = close_scope(environment)
    assert_true(not report.has_failures())


def requester_cancellation_returns_actual_success() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = independent_cache(plan, environment, True)
    var key: CacheKey[Int]
    try:
        key = cache.prepare_key(6)
    except preserved:
        raise Error("independent key admission failed")
    var recipe = cache.get_prepared[Environment](key^, construction)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var state = _GraphState[SharedValue[Int], SharedValue[Int], Environment]()
    var context = RunContext()
    while environment.stats.value().loads.load() == 0:
        var pending = state._unsafe_poll(recipe, environment, context)
        assert_true(not pending)
    var accepted = cache._unsafe_inner.value().state.active.get(0).try_clone()
    context.request_cancel()
    var cancelled = state._unsafe_poll(recipe, environment, context)
    assert_true(not cancelled)
    assert_true(accepted.value().cancellation.is_requested())
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    var result: Optional[
        Outcome[SharedValue[Int], FailureReason[SharedValue[Int]]]
    ] = None
    while not result:
        result = state._unsafe_poll(recipe, environment, context)
    var value = success(result.take())
    assert_equal(value.with_value(number), 60)
    assert_equal(context.mask_depth, 0)
    var entry = accepted._unsafe_mut_pointer()
    with BlockingScopedLock(entry[].gate):
        assert_true(not entry[].load)
        assert_true(not entry[].load_checked_out)
    var report = close_scope(environment)
    assert_true(not report.has_failures())


def main() raises:
    observer_loss_joins()
    normal_shutdown_waits_without_cancel()
    requester_cancellation_returns_actual_success()
    print(
        "Cache independent: observer loss cancels and joins; normal shutdown"
        " waits without cancellation: PASS"
    )
