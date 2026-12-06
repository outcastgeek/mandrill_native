"""Prepared weak associations and payload cells refuse admission before invoking loaders."""
from std.atomic import Atomic
from std.os import abort
from std.testing import assert_equal, assert_true
from effect.cache.weak.runtime import WeakCache
from effect.cache.weak.values import WeakCacheValue
from effect.cache.weak.storage import (
    PreparedWeakCacheCapacity,
    PreparedWeakCacheStorage,
)
from effect.cache.weak.construction import loader_demand_for
from effect.cache.shared import SharedValue
from effect.cache.errors import PreparedCacheRefusals
from effect.core.capture import UnsafeAuditedCapture
from effect.core.computation import _GraphState
from effect.core.outcome import Outcome, FailureReason
from effect.memory.storage import MemoryPlan, SharedSlot, MemoryError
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


struct Facts(Movable):
    var calls: Atomic[Int64]
    var active: Atomic[Int64]
    var code: Atomic[Int64]
    var requested: Atomic[Int64]
    var available: Atomic[Int64]

    def __init__(out self):
        self.calls = Atomic[Int64](0)
        self.active = Atomic[Int64](0)
        self.code = Atomic[Int64](0)
        self.requested = Atomic[Int64](0)
        self.available = Atomic[Int64](0)


@fieldwise_init
struct Mapper(Movable, UnsafeAuditedCapture, def(MemoryError) -> Int):
    var facts: SharedSlot[Facts]

    @staticmethod
    def audit_capture():
        pass

    def __call__(self, error: MemoryError) -> Int:
        record(self.facts, error)
        return -error.code


def record(facts: SharedSlot[Facts], error: MemoryError):
    _ = facts._unsafe_mut_pointer()[].calls.fetch_add(1)
    facts._unsafe_mut_pointer()[].code.store(Int64(error.code))
    facts._unsafe_mut_pointer()[].requested.store(Int64(error.requested))
    facts._unsafe_mut_pointer()[].available.store(Int64(error.available))


@fieldwise_init
struct Refusals(Movable):
    var memory: SharedValue[Int]
    var active: SharedValue[Int]
    var facts: SharedSlot[Facts]


def memory_refusal(capture: Refusals, error: MemoryError) -> SharedValue[Int]:
    record(capture.facts, error)
    try:
        return capture.memory.try_clone()
    except:
        abort()


def active_refusal(capture: Refusals) -> SharedValue[Int]:
    _ = capture.facts._unsafe_mut_pointer()[].active.fetch_add(1)
    try:
        return capture.active.try_clone()
    except:
        abort()


def install(
    plan: MemoryPlan,
    mut environment: Environment,
    associations: Int,
    shared: Bool = False,
    payloads: Int = 0,
) raises -> Tuple[Cache, SharedSlot[Facts]]:
    var construction = environment.recipes.try_clone()
    var facts = environment.frames.reserve[Facts]().initialize(Facts()).share()
    var capacity = PreparedWeakCacheCapacity(associations, 1, 4, 4, 4)
    var demand = loader_demand_for[Key, Payload, Int, Services]()
    var cache_capacity = capacity.cache()
    if payloads:
        cache_capacity.values = payloads
    var storage = PreparedWeakCacheStorage[
        Key, Payload, Int
    ].prepare_with_cache(plan, associations, cache_capacity, demand)
    var cache: Cache
    if shared:
        var refusals = PreparedCacheRefusals[Int].captured[
            Refusals, memory_refusal, active_refusal
        ](
            Refusals(
                SharedValue[Int].prepare(
                    environment.frames, -MemoryError.NoSlot
                ),
                SharedValue[Int].prepare(environment.frames, -71),
                facts.try_clone(),
            ),
            construction,
        )
        cache = success(
            run(
                Cache.make_with_prepared_refusals[
                    Services, Environment, retain_services
                ](storage^, refusals^, construction),
                environment,
            )
        )
    else:
        cache = success(
            run(
                Cache.make_with_prepared_storage[
                    Services, Environment, retain_services, Mapper
                ](storage^, Mapper(facts.try_clone()), construction),
                environment,
            )
        )
    return (cache^, facts^)


def association_capacity_and_row_reuse(shared: Bool) raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache, facts = install(plan, environment, 1, shared)
    var first_key = SharedValue[Key].prepare(environment.frames, Key(1))
    var second_key = SharedValue[Key].prepare(environment.frames, Key(2))
    var first = success(
        run(
            cache.get[Business, Factory, retain_business](
                first_key, factory(11, business), construction
            ),
            business,
        )
    )
    var retained = first.try_clone()
    _ = first^
    _ = first_key^
    # A dead key does not release an association while a consumer owns it.
    var next = cache.get[Business, Factory, retain_business](
        second_key, factory(17, business), construction
    )
    var denied = expected(run(next, business))
    assert_equal(denied.with_value(number), -MemoryError.NoSlot)
    assert_equal(facts.value().calls.load(), 1)
    assert_equal(facts.value().code.load(), Int64(MemoryError.NoSlot))
    assert_equal(facts.value().requested.load(), 1)
    assert_equal(facts.value().available.load(), 0)
    assert_equal(environment.stats.value().factories.load(), 1)
    assert_equal(retained.with_value(payload_number), 11)
    _ = retained^
    var reused = success(run(next, business))
    assert_equal(reused.with_value(payload_number), 17)
    assert_equal(environment.stats.value().factories.load(), 2)
    _ = second_key^
    assert_true(not close_scope(environment).has_failures())


def payload_capacity_before_business() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache, facts = install(plan, environment, 2, False, 1)
    var first_key = SharedValue[Key].prepare(environment.frames, Key(1))
    var second_key = SharedValue[Key].prepare(environment.frames, Key(2))
    var held = success(
        run(
            cache.get[Business, Factory, retain_business](
                first_key, factory(19, business), construction
            ),
            business,
        )
    )
    var query = cache.get[Business, Factory, retain_business](
        second_key, factory(23, business), construction
    )
    var denied = expected(run(query, business))
    assert_equal(denied.with_value(number), -MemoryError.NoSlot)
    assert_equal(facts.value().code.load(), Int64(MemoryError.NoSlot))
    assert_equal(environment.stats.value().factories.load(), 1)
    _ = held^
    var recovered = success(run(query, business))
    assert_equal(recovered.with_value(payload_number), 23)
    assert_equal(environment.stats.value().factories.load(), 2)
    _ = first_key^
    _ = second_key^
    assert_true(not close_scope(environment).has_failures())


def active_capacity_and_claim_rollback() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache, facts = install(plan, environment, 2, True)
    var first_key = SharedValue[Key].prepare(environment.frames, Key(1))
    var second_key = SharedValue[Key].prepare(environment.frames, Key(2))
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var query = cache.get[Business, Factory, retain_business](
        first_key, factory(29, business), construction
    )
    var state = _GraphState[Value, SharedValue[Int], Business]()
    var context = RunContext()
    while environment.stats.value().loads.load() == 0:
        assert_true(not state._unsafe_poll(query, business, context))
    var other = cache.get[Business, Factory, retain_business](
        second_key, factory(31, business), construction
    )
    var refused = expected(run(other, business))
    assert_equal(refused.with_value(number), -71)
    assert_equal(facts.value().active.load(), 1)
    assert_equal(environment.stats.value().factories.load(), 1)
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    var completed: Optional[
        Outcome[Value, FailureReason[SharedValue[Int]]]
    ] = None
    while not completed:
        completed = state._unsafe_poll(query, business, context)
    var first = success(completed.take())
    assert_equal(first.with_value(payload_number), 29)
    var next = success(run(other, business))
    assert_equal(next.with_value(payload_number), 31)
    assert_equal(environment.stats.value().factories.load(), 2)
    _ = first_key^
    _ = second_key^
    assert_true(not close_scope(environment).has_failures())


def failed_rows_are_reusable() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache, facts = install(plan, environment, 1)
    var first_key = SharedValue[Key].prepare(environment.frames, Key(1))
    var second_key = SharedValue[Key].prepare(environment.frames, Key(2))
    var failed = expected(
        run(
            cache.get[Business, Factory, retain_business](
                first_key, factory(-7, business), construction
            ),
            business,
        )
    )
    assert_equal(failed.with_value(number), 7)
    var fresh = success(
        run(
            cache.get[Business, Factory, retain_business](
                second_key, factory(37, business), construction
            ),
            business,
        )
    )
    assert_equal(fresh.with_value(payload_number), 37)
    assert_equal(environment.stats.value().factories.load(), 2)
    assert_equal(facts.value().calls.load(), 0)
    _ = first_key^
    _ = second_key^
    assert_true(not close_scope(environment).has_failures())


def main() raises:
    association_capacity_and_row_reuse(False)
    association_capacity_and_row_reuse(True)
    payload_capacity_before_business()
    active_capacity_and_claim_rollback()
    failed_rows_are_reusable()
    print(
        "WeakCache prepared association/value bounds, exact refusal and claim"
        " reuse: PASS"
    )
