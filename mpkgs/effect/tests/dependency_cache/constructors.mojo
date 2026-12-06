"""Borrowed and fixed-index constructors retain the ordinary scoped cache contract."""
from std.testing import assert_equal, assert_true
from effect.cache.dependency.runtime import (
    DependencyCache,
    PreparedDependencyCacheIndex,
)
from effect.cache.dependency.policy import (
    DependencyCachePolicy,
    DependencyCacheCoalescingPolicy,
)
from effect.cache.dependency.values import DependencyValue
from effect.cache.entry import EntryKey
from effect.cache.policy import CacheTtl
from effect.core.computation import Effect
from effect.memory.storage import MemoryPlan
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
    close_scope,
    payload_number,
    equal,
    keep,
)


def borrowed(
    mut environment: Environment, coalescing: Bool
) raises -> DependencyCache[Int, Int, Payload, Int]:
    var construction = environment.recipes.try_clone()
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()

    def loader(
        key: Int,
    ) {var recipes^, var stats^} -> Effect[Loaded, Int, Business]:
        return load_number(key, recipes, stats)

    if coalescing:
        var policy = DependencyCacheCoalescingPolicy[Int, Int].functions(
            1, 2, equal, equal
        )
        return success(
            run(
                DependencyCache[Int, Int, Payload, Int].make_coalescing[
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
    var policy = DependencyCachePolicy[Int, Int, Payload, Int].functions(
        2,
        1,
        2,
        equal,
        equal,
        keep,
        CacheTtl[DependencyValue[Payload, Int], Domain].fixed(),
    )
    return success(
        run(
            DependencyCache[Int, Int, Payload, Int].make[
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


def indexed(
    mut environment: Environment, mut plan: MemoryPlan, coalescing: Bool
) raises -> DependencyCache[Int, Int, Payload, Int]:
    var construction = environment.recipes.try_clone()
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()

    def loader(
        var key: EntryKey[Int],
    ) {var recipes^, var stats^} -> Effect[Loaded, Int, Business]:
        return load_number(key.value(), recipes, stats)

    var index = PreparedDependencyCacheIndex[Int, Int, Payload, Int].prepare(
        plan, 0 if coalescing else 2, 1, 4, 4, 4
    )
    if coalescing:
        var policy = DependencyCacheCoalescingPolicy[Int, Int].functions(
            1, 2, equal, equal
        )
        return success(
            run(
                DependencyCache[
                    Int, Int, Payload, Int
                ].make_coalescing_with_prepared_index[
                    Services,
                    Business,
                    Environment,
                    type_of(loader),
                    retain_services,
                    make_business,
                ](
                    policy^, index^, loader^, construction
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
        CacheTtl[DependencyValue[Payload, Int], Domain].fixed(),
    )
    return success(
        run(
            DependencyCache[Int, Int, Payload, Int].make_with_prepared_index[
                Services,
                Business,
                Environment,
                type_of(loader),
                retain_services,
                make_business,
            ](policy^, index^, loader^, construction),
            environment,
        )
    )


def consume(indexed_storage: Bool, coalescing: Bool) raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var cache: DependencyCache[Int, Int, Payload, Int]
    if indexed_storage:
        cache = indexed(environment, plan, coalescing)
    else:
        cache = borrowed(environment, coalescing)
    var construction = environment.recipes.try_clone()
    assert_equal(environment.stats.value().factories.load(), 0)
    var first = success(
        run(cache.get[Environment](2, construction), environment)
    )
    var second = success(
        run(cache.get[Environment](2, construction), environment)
    )
    assert_equal(first.with_value(payload_number), 20)
    assert_equal(second.with_value(payload_number), 20)
    assert_equal(
        environment.stats.value().factories.load(),
        Int64(2 if coalescing else 1),
    )
    assert_equal(first.same_value(second), not coalescing)
    _ = success(
        run(
            cache.invalidate_dependency[Environment](20, construction),
            environment,
        )
    )
    assert_true(
        not success(
            run(cache.try_get[Environment](2, construction), environment)
        )
    )
    assert_true(not close_scope(environment).has_failures())


def main() raises:
    consume(False, False)
    consume(False, True)
    consume(True, False)
    consume(True, True)
    print(
        "DependencyCache borrowed and prepared-index constructor consumers:"
        " PASS"
    )
