"""All public weak-cache constructors keep scope, identity and loader ownership."""
from std.testing import assert_equal, assert_true
from effect.cache.weak.runtime import WeakCache
from effect.cache.shared import SharedValue
from effect.memory.storage import MemoryPlan
from prepared import install
from support import (
    Key,
    Payload,
    Factory,
    Services,
    Business,
    Environment,
    make_environment,
    retain_services,
    make_business,
    retain_business,
    factory,
    run,
    success,
    close_scope,
    payload_number,
)


def consume(mode: Int) raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache: WeakCache[Key, Payload, Int]
    if mode == 0:
        var preparing = WeakCache[Key, Payload, Int].make[
            Services, Environment, retain_services
        ](construction)
        assert_equal(environment.stats.value().factories.load(), 0)
        cache = success(run(preparing, environment))
    else:
        var prepared_cache, facts = install(plan, environment, 2, mode == 2)
        cache = prepared_cache^
        assert_equal(facts.value().calls.load(), 0)
    var business = make_business(environment)
    var identity = SharedValue[Key].prepare(environment.frames, Key(7))
    var querying = cache.get[Business, Factory, retain_business](
        identity, factory(31, business), construction
    )
    assert_equal(environment.stats.value().factories.load(), 0)
    var first = success(run(querying, business))
    assert_equal(first.with_value(payload_number), 31)
    var second = success(
        run(
            cache.get[Business, Factory, retain_business](
                identity, factory(99, business), construction
            ),
            business,
        )
    )
    assert_equal(second.with_value(payload_number), 31)
    _ = identity^
    assert_equal(environment.stats.value().factories.load(), 1)
    assert_true(not close_scope(environment).has_failures())
    # Consumer handles retain the payload after the index and engine close.
    assert_equal(first.with_value(payload_number), 31)
    assert_equal(second.with_value(payload_number), 31)


def main() raises:
    consume(0)
    consume(1)
    consume(2)
    print(
        "WeakCache ordinary, prepared mapper and prepared refusal constructors:"
        " PASS"
    )
