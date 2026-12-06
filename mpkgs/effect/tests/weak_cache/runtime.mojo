"""Public weak pointer identity, partition reuse and consumer-owned association lifetime."""
from std.testing import assert_equal, assert_true, assert_false
from effect.cache.weak.runtime import WeakCache
from effect.cache.weak.values import WeakCacheValue
from effect.cache.weak.partition import CachePartition
from effect.cache.shared import SharedValue
from effect.core.computation import _GraphState
from effect.core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    Refusal,
    ProviderFailure,
    Finalization,
)
from effect.memory.storage import MemoryPlan
from effect.runtime.poll import RunContext
from support import (
    Key,
    Payload,
    Factory,
    Services,
    Business,
    Environment,
    make_environment,
    make_business,
    retain_services,
    retain_business,
    factory,
    run,
    success,
    expected,
    close_scope,
    payload_number,
    number,
)

comptime Cache = WeakCache[Key, Payload, Int]
comptime Value = WeakCacheValue[Key, Payload, Int]


def new_cache(mut environment: Environment) raises -> Cache:
    var construction = environment.recipes.try_clone()
    return success(
        run(
            Cache.make[Services, Environment, retain_services](construction),
            environment,
        )
    )


def has_defect[
    A: Movable & Deinitable
](
    var outcome: Outcome[A, FailureReason[SharedValue[Int]]], expected_code: Int
) -> Bool:
    try:
        _ = outcome^.take()
    except reason:
        return reason.visit(
            lambda (value: SharedValue[Int]) -> Bool: False,
            lambda (value: Refusal) -> Bool: False,
            lambda () -> Bool: False,
            lambda (value: ProviderFailure) -> Bool: False,
            lambda (value: Defect) {expected_code} -> Bool: value.kind()
            .reason.value()
            .code()
            == expected_code,
            lambda (value: Finalization[SharedValue[Int]]) -> Bool: False,
        )
    return False


def identities_and_partitions() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(environment)
    var alias = cache.try_clone()
    var key = SharedValue[Key].prepare(environment.frames, Key(7))
    var same_key = key.try_clone()
    var equal_payload = SharedValue[Key].prepare(environment.frames, Key(7))
    var query = cache.get[Business, Factory, retain_business](
        key, factory(11, business), construction
    )
    assert_equal(environment.stats.value().factories.load(), 0)
    var first = success(run(query, business))
    assert_equal(first.with_value(payload_number), 11)
    var owner = first.try_clone()
    _ = first^
    var retained = success(
        run(
            alias.get[Business, Factory, retain_business](
                same_key, factory(99, business), construction
            ),
            business,
        )
    )
    assert_equal(retained.with_value(payload_number), 11)
    assert_equal(environment.stats.value().factories.load(), 1)
    var distinct = success(
        run(
            cache.get[Business, Factory, retain_business](
                equal_payload, factory(22, business), construction
            ),
            business,
        )
    )
    assert_equal(distinct.with_value(payload_number), 22)
    assert_equal(environment.stats.value().factories.load(), 2)
    var named = success(
        run(
            cache.get_partition[Business, Factory, retain_business](
                CachePartition.named("a", environment.frames),
                key,
                factory(33, business),
                construction,
            ),
            business,
        )
    )
    var same_name = success(
        run(
            cache.get_partition[Business, Factory, retain_business](
                CachePartition.named("a", environment.frames),
                key,
                factory(999, business),
                construction,
            ),
            business,
        )
    )
    assert_equal(named.with_value(payload_number), 33)
    assert_equal(same_name.with_value(payload_number), 33)
    assert_equal(environment.stats.value().factories.load(), 3)
    var empty_name = success(
        run(
            cache.get_partition[Business, Factory, retain_business](
                CachePartition.named("", environment.frames),
                key,
                factory(44, business),
                construction,
            ),
            business,
        )
    )
    assert_equal(empty_name.with_value(payload_number), 44)
    assert_equal(environment.stats.value().factories.load(), 4)
    assert_equal(owner.with_value(payload_number), 11)
    _ = equal_payload^
    _ = same_key^
    _ = key^
    assert_true(not close_scope(environment).has_failures())


def last_consumer_releases_association() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(environment)
    var key = SharedValue[Key].prepare(environment.frames, Key(1))
    var query = cache.get[Business, Factory, retain_business](
        key, factory(17, business), construction
    )
    var first = success(run(query, business))
    var alias = first.try_clone()
    _ = first^
    assert_equal(environment.stats.value().drops.load(), 0)
    _ = alias^
    assert_equal(environment.stats.value().drops.load(), 1)
    # A live key alone cannot retain the completed association.
    var next = success(run(query, business))
    assert_equal(next.with_value(payload_number), 17)
    assert_equal(environment.stats.value().factories.load(), 2)
    _ = next^
    _ = key^
    assert_equal(environment.stats.value().drops.load(), 2)
    assert_true(not close_scope(environment).has_failures())


def value_to_key_does_not_retain_itself() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(environment)
    var key = SharedValue[Key].prepare(environment.frames, Key(2))
    var weak = key.downgrade()
    var query = cache.get[Business, Factory, retain_business](
        key, factory(19, business, key.try_clone()), construction
    )
    var value = success(run(query, business))
    _ = query^
    _ = key^
    var held = weak.upgrade()
    assert_true(Bool(held))
    _ = held^
    assert_equal(value.with_value(payload_number), 19)
    _ = value^
    assert_false(Bool(weak.upgrade()))
    assert_equal(environment.stats.value().drops.load(), 1)
    assert_true(not close_scope(environment).has_failures())


def dead_key_and_typed_failures() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(environment)
    var key = SharedValue[Key].prepare(environment.frames, Key(3))
    var query = cache.get[Business, Factory, retain_business](
        key, factory(23, business), construction
    )
    _ = key^
    assert_true(
        has_defect(
            run(query, business), LibraryDefect.WeakCacheKeyDropped.code()
        )
    )
    assert_equal(environment.stats.value().factories.load(), 0)
    var live = SharedValue[Key].prepare(environment.frames, Key(3))
    var failure = cache.get[Business, Factory, retain_business](
        live, factory(-7, business), construction
    )
    for _ in range(2):
        var error = expected(run(failure, business))
        assert_equal(error.with_value(number), 7)
    assert_equal(environment.stats.value().factories.load(), 2)
    _ = live^
    assert_true(not close_scope(environment).has_failures())


def sharing_and_observer_cancellation() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(environment)
    var key = SharedValue[Key].prepare(environment.frames, Key(5))
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var first_recipe = cache.get[Business, Factory, retain_business](
        key, factory(29, business), construction
    )
    var first = _GraphState[Value, SharedValue[Int], Business]()
    var first_context = RunContext()
    while environment.stats.value().loads.load() == 0:
        assert_true(
            not first._unsafe_poll(first_recipe, business, first_context)
        )
    var next_recipe = cache.get[Business, Factory, retain_business](
        key, factory(99, business), construction
    )
    var shared = _GraphState[Value, SharedValue[Int], Business]()
    var shared_context = RunContext()
    assert_true(not shared._unsafe_poll(next_recipe, business, shared_context))
    assert_equal(environment.stats.value().factories.load(), 1)
    first_context.request_cancel()
    var cancelled: Optional[
        Outcome[Value, FailureReason[SharedValue[Int]]]
    ] = None
    while not cancelled:
        cancelled = first._unsafe_poll(first_recipe, business, first_context)
    var interrupted = False
    try:
        var terminal = cancelled.take()
        _ = terminal^.take()
    except reason:
        interrupted = reason.is_interrupted()
    assert_true(interrupted)
    assert_equal(environment.stats.value().interrupts.load(), 0)
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    var ready: Optional[Outcome[Value, FailureReason[SharedValue[Int]]]] = None
    while not ready:
        ready = shared._unsafe_poll(next_recipe, business, shared_context)
    var value = success(ready.take())
    assert_equal(value.with_value(payload_number), 29)
    assert_equal(environment.stats.value().factories.load(), 1)
    _ = key^
    assert_true(not close_scope(environment).has_failures())


def main() raises:
    identities_and_partitions()
    last_consumer_releases_association()
    value_to_key_does_not_retain_itself()
    dead_key_and_typed_failures()
    sharing_and_observer_cancellation()
    print(
        "WeakCache pointer identity, partitions, weak lifetime and shared"
        " native work: PASS"
    )
