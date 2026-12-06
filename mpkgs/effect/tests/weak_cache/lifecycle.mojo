"""Public weak invalidation and close join owned loaders across partitions."""
from std.testing import assert_equal, assert_true
from std.utils.lock import BlockingScopedLock
from effect.core.computation import _GraphState
from effect.core.outcome import Outcome, FailureReason, LibraryDefect
from effect.cache.shared import SharedValue
from effect.cache.weak.runtime import WeakCache
from effect.cache.weak.values import WeakCacheValue, Key as IndexKey
from effect.cache.weak.partition import CachePartition
from effect.cache.weak.storage import (
    PreparedWeakCacheStorage,
    PreparedWeakCacheCapacity,
)
from effect.cache.weak.construction import loader_demand_for
from effect.memory.storage import MemoryPlan, MemoryError
from effect.runtime.poll import RunContext
from effect.cache.lookup import (
    SelectedCacheEntry,
    select_entry,
    observe_selected,
)
from effect.cache.entry import EntryKey
from support import (
    Key,
    Payload,
    Services,
    Environment,
    Business,
    Factory,
    make_environment,
    make_business,
    retain_services,
    retain_business,
    factory,
    load_number,
    run,
    success,
    close_scope,
    payload_number,
)
from runtime import new_cache, has_defect

comptime Cache = WeakCache[Key, Payload, Int]
comptime Value = WeakCacheValue[Key, Payload, Int]


def mapped_memory(error: MemoryError) -> Int:
    return -error.code


def cache_mode(
    mut environment: Environment, plan: MemoryPlan, prepared: Bool
) raises -> Cache:
    if not prepared:
        return new_cache(environment)
    var capacity = PreparedWeakCacheCapacity(4, 2, 4, 4, 8)
    var storage = PreparedWeakCacheStorage[Key, Payload, Int].prepare(
        plan, capacity, loader_demand_for[Key, Payload, Int, Services]()
    )
    var construction = environment.recipes.try_clone()
    return success(
        run(
            Cache.make_with_prepared_storage[
                Services, Environment, retain_services, type_of(mapped_memory)
            ](storage^, mapped_memory, construction),
            environment,
        )
    )


def was_interrupted[
    A: Movable & Deinitable
](var outcome: Outcome[A, FailureReason[SharedValue[Int]]]) -> Bool:
    try:
        _ = outcome^.take()
    except reason:
        return reason.is_interrupted()
    return False


def all_partitions(prepared: Bool) raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache = cache_mode(environment, plan, prepared)
    var key = SharedValue[Key].prepare(environment.frames, Key(1))
    var other = SharedValue[Key].prepare(environment.frames, Key(1))
    var first = success(
        run(
            cache.get[Business, Factory, retain_business](
                key, factory(11, business), construction
            ),
            business,
        )
    )
    var named = success(
        run(
            cache.get_partition[Business, Factory, retain_business](
                CachePartition.named("named", environment.frames),
                key,
                factory(22, business),
                construction,
            ),
            business,
        )
    )
    var unrelated = success(
        run(
            cache.get[Business, Factory, retain_business](
                other, factory(33, business), construction
            ),
            business,
        )
    )
    var recipe = cache.invalidate[Environment](key, construction)
    assert_true(not first._entry.value().is_invalidated())
    _ = success(run(recipe, environment))
    assert_true(first._entry.value().is_invalidated())
    assert_true(named._entry.value().is_invalidated())
    assert_true(not unrelated._entry.value().is_invalidated())
    assert_equal(first.with_value(payload_number), 11)
    assert_equal(named.with_value(payload_number), 22)
    var fresh = success(
        run(
            cache.get[Business, Factory, retain_business](
                key, factory(44, business), construction
            ),
            business,
        )
    )
    var fresh_named = success(
        run(
            cache.get_partition[Business, Factory, retain_business](
                CachePartition.named("named", environment.frames),
                key,
                factory(55, business),
                construction,
            ),
            business,
        )
    )
    assert_equal(fresh.with_value(payload_number), 44)
    assert_equal(fresh_named.with_value(payload_number), 55)
    _ = success(run(recipe, environment))
    _ = key^
    _ = other^
    assert_true(fresh._entry.value().is_invalidated())
    assert_true(fresh_named._entry.value().is_invalidated())
    assert_true(not close_scope(environment).has_failures())
    assert_true(unrelated._entry.value().is_invalidated())
    assert_equal(unrelated.with_value(payload_number), 33)


def pending_invalidation(prepared: Bool) raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache = cache_mode(environment, plan, prepared)
    var key = SharedValue[Key].prepare(environment.frames, Key(2))
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var recipe = cache.get[Business, Factory, retain_business](
        key, factory(66, business), construction
    )
    var graph = _GraphState[Value, SharedValue[Int], Business]()
    var context = RunContext()
    while environment.stats.value().loads.load() == 0:
        assert_true(not graph._unsafe_poll(recipe, business, context))
    _ = success(
        run(cache.invalidate[Environment](key, construction), environment)
    )
    var terminal: Optional[
        Outcome[Value, FailureReason[SharedValue[Int]]]
    ] = None
    while not terminal:
        terminal = graph._unsafe_poll(recipe, business, context)
    assert_true(was_interrupted(terminal.take()))
    assert_true(environment.stats.value().interrupts.load() > 0)
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    var fresh = success(
        run(
            cache.get[Business, Factory, retain_business](
                key, factory(77, business), construction
            ),
            business,
        )
    )
    _ = key^
    assert_equal(fresh.with_value(payload_number), 77)
    assert_equal(environment.stats.value().loads.load(), 2)
    assert_true(not close_scope(environment).has_failures())


def shutdown_and_scope_close(prepared: Bool) raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache = cache_mode(environment, plan, prepared)
    var alias = cache.try_clone()
    var key = SharedValue[Key].prepare(environment.frames, Key(3))
    var held = success(
        run(
            cache.get[Business, Factory, retain_business](
                key, factory(88, business), construction
            ),
            business,
        )
    )
    var first = success(
        run(cache.shutdown[Environment](construction), environment)
    )
    var repeated = success(
        run(alias.shutdown[Environment](construction), environment)
    )
    assert_true(first.is_clean())
    assert_true(repeated.is_clean())
    assert_true(held._entry.value().is_invalidated())
    assert_equal(held.with_value(payload_number), 88)
    assert_true(
        has_defect(
            run(
                alias.get[Business, Factory, retain_business](
                    key, factory(99, business), construction
                ),
                business,
            ),
            LibraryDefect.CacheClosed.code(),
        )
    )
    _ = key^
    assert_true(not close_scope(environment).has_failures())
    assert_equal(held.with_value(payload_number), 88)


def pending_scope_close(prepared: Bool) raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache = cache_mode(environment, plan, prepared)
    var key = SharedValue[Key].prepare(environment.frames, Key(4))
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var recipe = cache.get[Business, Factory, retain_business](
        key, factory(111, business), construction
    )
    var graph = _GraphState[Value, SharedValue[Int], Business]()
    var context = RunContext()
    while environment.stats.value().loads.load() == 0:
        assert_true(not graph._unsafe_poll(recipe, business, context))
    assert_true(not close_scope(environment).has_failures())
    var terminal: Optional[
        Outcome[Value, FailureReason[SharedValue[Int]]]
    ] = None
    while not terminal:
        terminal = graph._unsafe_poll(recipe, business, context)
    assert_true(was_interrupted(terminal.take()))
    assert_true(environment.stats.value().interrupts.load() > 0)
    assert_true(
        has_defect(
            run(
                cache.get[Business, Factory, retain_business](
                    key, factory(222, business), construction
                ),
                business,
            ),
            LibraryDefect.CacheClosed.code(),
        )
    )
    _ = key^


def prepared_unpublished_claim() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var business = make_business(environment)
    var construction = environment.recipes.try_clone()
    var cache = cache_mode(environment, plan, True)
    var key = SharedValue[Key].prepare(environment.frames, Key(5))
    var identity = key.downgrade()
    var root = cache._inner._unsafe_mut_pointer()
    var generation: Optional[UInt128] = None
    try:
        with BlockingScopedLock(root[].gate):
            var selection = root[].entries.select(
                identity, CachePartition.default()
            )
            var existing, claim = selection^.into_parts()
            generation = claim
    except error:
        raise Error("prepared association claim refused")
    assert_true(Bool(generation))
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var program = load_number(333, business.stats, business.recipes)
    var recipe_key = IndexKey[Key, Payload, Int].from_program[
        Business, retain_business
    ](
        identity.try_clone(),
        CachePartition.default(),
        program^,
        retain_business(business),
        construction,
    )
    var selected: Optional[
        SelectedCacheEntry[IndexKey[Key, Payload, Int], Payload, Int]
    ] = None
    var context = RunContext()
    var owned: EntryKey[IndexKey[Key, Payload, Int]]
    try:
        owned = root[].cache.prepare_key(recipe_key^).into_entry_key()
    except error:
        raise Error("prepared key storage refused")
    try:
        while not selected:
            selected = select_entry(root[].cache, owned, context)
    except reason:
        raise Error("prepared core selection refused")
    var entry = selected.value().entry.try_clone()
    # Real core work exists, while this prepared row still owns only its
    # unpublished generation claim. Core identity invalidation must fence it.
    _ = success(
        run(cache.invalidate[Environment](key, construction), environment)
    )
    _ = key^
    assert_true(entry.value().is_invalidated())
    var published = True
    var previous: Optional[type_of(entry)] = None
    var unused = entry.downgrade()
    try:
        with BlockingScopedLock(root[].gate):
            var accepted, old, rejected = root[].entries.publish(
                generation, entry, unused^
            )
            published = accepted
            previous = old^
            _ = rejected^
            root[].entries.release_claim(generation.value())
    except error:
        raise Error("prepared association publication refused")
    assert_true(not published)
    _ = previous^
    var observer = observe_selected(root[].cache.try_clone(), selected.take())
    var terminal: Optional[
        Outcome[SharedValue[Payload], FailureReason[SharedValue[Int]]]
    ] = None
    while not terminal:
        terminal = observer.poll(context)
    assert_true(was_interrupted(terminal.take()))
    assert_true(not close_scope(environment).has_failures())


def main() raises:
    all_partitions(False)
    all_partitions(True)
    pending_invalidation(False)
    pending_invalidation(True)
    shutdown_and_scope_close(False)
    shutdown_and_scope_close(True)
    pending_scope_close(False)
    pending_scope_close(True)
    prepared_unpublished_claim()
