"""Public retained/coalescing dependency caches use actual scoped native loaders."""
from std.testing import assert_equal, assert_true
from effect.cache.dependency.runtime import DependencyCache
from effect.cache.dependency.policy import (
    DependencyCachePolicy,
    DependencyCacheCoalescingPolicy,
)
from effect.cache.dependency.values import DependencyValue
from effect.cache.shared import SharedValue
from effect.cache.entry import EntryKey
from effect.cache.config import CacheLookup, CacheObservation
from effect.cache.policy import CacheTtl
from effect.core.computation import Effect, _GraphState
from effect.core.outcome import Outcome, FailureReason
from effect.memory.storage import MemoryPlan
from effect.memory.buffer import PreparedValues
from effect.runtime.poll import RunContext
from effect.time.schedule import Duration
from support import (
    Domain,
    Payload,
    Loaded,
    Services,
    Business,
    Environment,
    make_environment,
    retain_services,
    make_business,
    load_number,
    run,
    success,
    expected,
    close_scope,
    payload_number,
    error_facts,
    error_load,
    equal,
    keep,
)


def new_cache(
    mut environment: Environment,
    coalescing: Bool = False,
    ttl: Optional[Duration] = None,
) raises -> DependencyCache[Int, Int, Payload, Int]:
    var construction = environment.recipes.try_clone()
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()

    def loader(
        var key: EntryKey[Int],
    ) {var recipes^, var stats^} -> Effect[Loaded, Int, Business]:
        return load_number(key.value(), recipes, stats)

    if coalescing:
        var policy = DependencyCacheCoalescingPolicy[Int, Int].functions(
            1, 2, equal, equal
        )
        return success(
            run(
                DependencyCache[
                    Int, Int, Payload, Int
                ].make_coalescing_with_shared_key[
                    Services,
                    Business,
                    Environment,
                    type_of(loader),
                    retain_services,
                    make_business,
                ](
                    policy^, loader^, construction
                ),
                environment,
            )
        )
    var policy = DependencyCachePolicy[Int, Int, Payload, Int].functions(
        2,
        1,
        2,
        equal,
        equal,
        keep,
        CacheTtl[DependencyValue[Payload, Int], Domain].fixed(ttl),
    )
    return success(
        run(
            DependencyCache[Int, Int, Payload, Int].make_with_shared_key[
                Services,
                Business,
                Environment,
                type_of(loader),
                retain_services,
                make_business,
            ](policy^, loader^, construction),
            environment,
        )
    )


def interrupted[
    A: Movable & Deinitable
](var outcome: Outcome[A, FailureReason[SharedValue[Domain]]]) -> Bool:
    try:
        _ = outcome^.take()
    except reason:
        return reason.is_interrupted()
    return False


def identities(
    environment: Environment, count: Int, start: Int
) raises -> PreparedValues[Int]:
    var values = PreparedValues[Int](environment.frames, count)
    for offset in range(count):
        values.append(start + offset)
    return values^


def retention_and_replacement() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(environment)
    var alias = cache.try_clone()
    assert_equal(environment.stats.value().factories.load(), 0)
    assert_true(
        not success(
            run(cache.try_get[Environment](1, construction), environment)
        )
    )
    assert_equal(environment.stats.value().factories.load(), 0)
    var query = cache.get_observed[Environment](1, construction)
    assert_equal(environment.stats.value().factories.load(), 0)
    var first = success(run(query, environment))
    var again = success(run(query, environment))
    assert_equal(first.observation.code, CacheObservation.Loaded)
    assert_equal(again.observation.code, CacheObservation.Retained)
    assert_true(first.value.same_value(again.value))
    assert_equal(first.value.with_value(payload_number), 10)
    _ = success(run(alias.get[Environment](2, construction), environment))
    _ = success(run(query, environment))
    _ = success(run(alias.get[Environment](3, construction), environment))
    assert_true(
        not success(
            run(cache.try_get[Environment](2, construction), environment)
        )
    )
    _ = success(
        run(
            cache.invalidate_dependency[Environment](999, construction),
            environment,
        )
    )
    var unrelated = success(
        run(cache.get[Environment](1, construction), environment)
    )
    assert_true(first.value.same_value(unrelated))
    _ = success(
        run(
            alias.invalidate_dependency[Environment](10, construction),
            environment,
        )
    )
    assert_true(
        not success(
            run(cache.try_get[Environment](1, construction), environment)
        )
    )
    assert_equal(first.value.with_value(payload_number), 10)
    var replacing = cache.set[Environment](
        7, Payload(77), identities(environment, 1, 70), construction
    )
    assert_true(
        not success(
            run(cache.try_get[Environment](7, construction), environment)
        )
    )
    _ = success(run(replacing, environment))
    var replacement = success(
        run(cache.get[Environment](7, construction), environment)
    )
    assert_equal(replacement.with_value(payload_number), 77)
    var excessive = cache.set[Environment](
        7, Payload(999), identities(environment, 3, 70), construction
    )
    var width = expected(run(excessive, environment))
    assert_equal(
        width.with_value(error_facts), (Domain.DependencyCapacity, 2, 3)
    )
    var preserved = success(
        run(cache.get[Environment](7, construction), environment)
    )
    assert_true(replacement.same_value(preserved))
    _ = success(
        run(cache.invalidate[Environment](7, construction), environment)
    )
    assert_true(
        not success(
            run(cache.try_get[Environment](7, construction), environment)
        )
    )
    _ = success(run(cache.clear[Environment](construction), environment))
    var loaded = success(
        run(cache.get[Environment](4, construction), environment)
    )
    assert_equal(loaded.with_value(payload_number), 40)
    var ended = success(
        run(cache.shutdown[Environment](construction), environment)
    )
    assert_true(ended.is_clean())
    assert_true(
        success(
            run(alias.shutdown[Environment](construction), environment)
        ).is_clean()
    )
    assert_true(
        not run(
            cache.get[Environment](4, construction), environment
        ).is_success()
    )
    assert_equal(replacement.with_value(payload_number), 77)
    assert_true(not close_scope(environment).has_failures())


def failures_and_dependency_width() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(environment)
    var failure = cache.get[Environment](-7, construction)
    var first = expected(run(failure, environment))
    var again = expected(run(failure, environment))
    assert_equal(first.with_value(error_load), 7)
    assert_true(first.same_value(again))
    assert_equal(environment.stats.value().factories.load(), 1)
    assert_true(
        not success(
            run(cache.try_get[Environment](-7, construction), environment)
        )
    )
    _ = success(
        run(
            cache.invalidate_dependency[Environment](999, construction),
            environment,
        )
    )
    _ = expected(run(failure, environment))
    assert_equal(environment.stats.value().factories.load(), 2)
    var too_wide = cache.get[Environment](99, construction)
    for _ in range(2):
        var width = expected(run(too_wide, environment))
        assert_equal(
            width.with_value(error_facts), (Domain.DependencyCapacity, 2, 3)
        )
    assert_equal(environment.stats.value().factories.load(), 4)
    var empty = success(
        run(cache.get[Environment](0, construction), environment)
    )
    _ = success(
        run(
            cache.invalidate_dependency[Environment](999, construction),
            environment,
        )
    )
    var still_empty = success(
        run(cache.get[Environment](0, construction), environment)
    )
    assert_true(empty.same_value(still_empty))
    assert_equal(environment.stats.value().factories.load(), 5)
    assert_true(not close_scope(environment).has_failures())


def sharing_and_active_admission() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(environment, True)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var first_recipe = cache.get_observed[Environment](1, construction)
    var first = _GraphState[
        CacheLookup[Payload], SharedValue[Domain], Environment
    ]()
    var first_context = RunContext()
    while environment.stats.value().loads.load() == 0:
        assert_true(
            not first._unsafe_poll(first_recipe, environment, first_context)
        )
    var shared_recipe = cache.get_observed[Environment](1, construction)
    var shared = _GraphState[
        CacheLookup[Payload], SharedValue[Domain], Environment
    ]()
    var shared_context = RunContext()
    assert_true(
        not shared._unsafe_poll(shared_recipe, environment, shared_context)
    )
    var denied = expected(
        run(cache.get[Environment](2, construction), environment)
    )
    assert_equal(denied.with_value(error_facts), (Domain.ActiveCapacity, 1, 0))
    assert_equal(environment.stats.value().factories.load(), 1)
    assert_true(
        not success(
            run(cache.try_get[Environment](1, construction), environment)
        )
    )
    first_context.request_cancel()
    var cancelled: Optional[
        Outcome[CacheLookup[Payload], FailureReason[SharedValue[Domain]]]
    ] = None
    while not cancelled:
        cancelled = first._unsafe_poll(first_recipe, environment, first_context)
    assert_true(interrupted(cancelled.take()))
    assert_equal(environment.stats.value().interrupts.load(), 0)
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    var ready: Optional[
        Outcome[CacheLookup[Payload], FailureReason[SharedValue[Domain]]]
    ] = None
    while not ready:
        ready = shared._unsafe_poll(shared_recipe, environment, shared_context)
    var loaded = success(ready.take())
    assert_equal(loaded.observation.code, CacheObservation.Shared)
    assert_equal(loaded.value.with_value(payload_number), 10)
    assert_true(
        not success(
            run(cache.try_get[Environment](1, construction), environment)
        )
    )
    var fresh = success(run(first_recipe, environment))
    assert_equal(fresh.observation.code, CacheObservation.Loaded)
    assert_true(not fresh.value.same_value(loaded.value))
    var failed = cache.get[Environment](-5, construction)
    _ = expected(run(failed, environment))
    _ = expected(run(failed, environment))
    assert_equal(environment.stats.value().factories.load(), 4)
    assert_true(not close_scope(environment).has_failures())


def unknown_dependencies_are_fenced() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(environment)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var recipe = cache.get[Environment](6, construction)
    var observer = _GraphState[
        SharedValue[Payload], SharedValue[Domain], Environment
    ]()
    var context = RunContext()
    while environment.stats.value().loads.load() == 0:
        assert_true(not observer._unsafe_poll(recipe, environment, context))
    _ = success(
        run(
            cache.invalidate_dependency[Environment](999, construction),
            environment,
        )
    )
    var cancelled: Optional[
        Outcome[SharedValue[Payload], FailureReason[SharedValue[Domain]]]
    ] = None
    while not cancelled:
        cancelled = observer._unsafe_poll(recipe, environment, context)
    assert_true(interrupted(cancelled.take()))
    assert_true(environment.stats.value().interrupts.load() > 0)
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    var new_value = success(run(recipe, environment))
    assert_equal(new_value.with_value(payload_number), 60)
    assert_equal(environment.stats.value().factories.load(), 2)
    assert_true(not close_scope(environment).has_failures())


def expiry_uses_environment_clock() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(environment, False, Duration.from_milliseconds(2))
    var query = cache.get[Environment](1, construction)
    var first = success(run(query, environment))
    environment.stats._unsafe_mut_pointer()[].now_ms.store(1)
    var retained = success(run(query, environment))
    assert_true(first.same_value(retained))
    environment.stats._unsafe_mut_pointer()[].now_ms.store(2)
    assert_true(
        not success(
            run(cache.try_get[Environment](1, construction), environment)
        )
    )
    assert_equal(environment.stats.value().factories.load(), 1)
    var renewed = success(run(query, environment))
    assert_true(not first.same_value(renewed))
    assert_equal(environment.stats.value().factories.load(), 2)
    assert_equal(first.with_value(payload_number), 10)
    assert_true(not close_scope(environment).has_failures())


def main() raises:
    retention_and_replacement()
    failures_and_dependency_width()
    sharing_and_active_admission()
    unknown_dependencies_are_fenced()
    expiry_uses_environment_clock()
    print(
        "DependencyCache retained and coalescing native lookup, bounds and"
        " dependency fencing: PASS"
    )
