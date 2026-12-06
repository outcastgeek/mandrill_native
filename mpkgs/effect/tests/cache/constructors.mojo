"""Concrete Cache constructor surfaces and original typed refusal mappings."""
from std.testing import assert_equal, assert_true
from effect.cache.runtime import Cache, Entry, Diagnostic
from effect.cache.entry import EntryKey
from effect.cache.shared import SharedValue
from effect.cache.index import PreparedCacheIndex
from effect.cache.prepared import (
    PreparedCacheCapacity,
    PreparedCacheStorage,
    CacheKey,
)
from effect.cache.config import CacheConfig, CacheOptions
from effect.cache.errors import PreparedCacheRefusals
from effect.cache.policy import (
    CachePolicy,
    CacheCapacity,
    CacheTtl,
    CacheAdmission,
)
from effect.cache.construction import prepared_loader_demand_for
from effect.core.computation import Effect, EffectConstruction
from effect.memory.storage import MemoryPlan, MemoryError, Partition, RegionKey
from support import (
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
    RefusalCapture,
    memory_refusal,
    active_refusal,
)


def equal(left: Int, right: Int) -> Bool:
    return left == right


def keep(error: Int) -> Bool:
    return True


def active_error() -> Int:
    return 71


def number(value: Int) -> Int:
    return value


def indexed_constructor() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()

    def loader(
        var key: EntryKey[Int],
    ) {var recipes^, var stats^} -> Effect[Int, Int, Business]:
        return load_number(key.value(), recipes, stats)

    var recorded = environment.stats.try_clone()

    def on_error(error: MemoryError) {var recorded^} -> Int:
        var state = recorded._unsafe_mut_pointer()
        _ = state[].memory_refusals.fetch_add(1)
        state[].last_memory_code.store(Int64(error.code))
        state[].last_memory_requested.store(Int64(error.requested))
        state[].last_memory_available.store(Int64(error.available))
        return 1000 + error.code

    var index = PreparedCacheIndex[
        Entry[Int, Int, Int], Diagnostic[Int, Int, Int]
    ].prepare(plan, 0, 1, 1, 1, 1)
    # The real startup contract refuses retention+active demand greater than the
    # caller's fixed index width, before invoking any loader factory.
    var config = CacheConfig[Int, Int](
        CachePolicy[Int, Int].functions(CacheCapacity.bounded(2), equal, keep),
        None,
    )
    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(), CacheAdmission[Int].bounded(1, active_error)
    )
    var installing: Effect[
        Cache[Int, Int, Int], SharedValue[Int], Environment
    ] = Cache[Int, Int, Int].make_with_prepared_index[
        Services,
        Business,
        Environment,
        type_of(loader),
        retain_services,
        make_business,
        type_of(on_error),
    ](
        config^, options^, index^, on_error^, loader^, construction
    )
    assert_equal(environment.stats.value().memory_refusals.load(), 0)
    var mapped = expected(run(installing, environment))
    assert_equal(mapped.with_value(number), 1000 + MemoryError.NoSlot)
    assert_equal(environment.stats.value().memory_refusals.load(), 1)
    assert_equal(
        environment.stats.value().last_memory_code.load(),
        Int64(MemoryError.NoSlot),
    )
    assert_equal(environment.stats.value().last_memory_requested.load(), 0)
    assert_equal(environment.stats.value().last_memory_available.load(), 0)
    assert_equal(environment.stats.value().factories.load(), 0)
    var report = close_scope(environment)
    assert_true(not report.has_failures())


def prepared_constructor() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()

    def loader(
        var key: CacheKey[Int],
    ) {var recipes^, var stats^} -> Effect[Int, Int, Business]:
        return load_number(key.value(), recipes, stats)

    var demand = prepared_loader_demand_for[
        Int, Int, Int, Services, Business, type_of(loader), make_business
    ]()
    var capacity = PreparedCacheCapacity(
        CacheCapacity.no_retention(), 1, 1, 1, 1, 1, 2, 1, 2, 4, 2, 0
    )
    var storage = PreparedCacheStorage[
        Int, Int, Int, Entry[Int, Int, Int], Diagnostic[Int, Int, Int]
    ].prepare(plan, capacity, demand)
    var view = storage.try_clone()
    var recorded = environment.stats.try_clone()

    def on_capacity(error: MemoryError) {var recorded^} -> Int:
        var state = recorded._unsafe_mut_pointer()
        _ = state[].memory_refusals.fetch_add(1)
        state[].last_memory_code.store(Int64(error.code))
        state[].last_memory_requested.store(Int64(error.requested))
        state[].last_memory_available.store(Int64(error.available))
        return 2000 + error.code

    var config = CacheConfig[Int, Int](
        CachePolicy[Int, Int].functions(
            CacheCapacity.no_retention(), equal, keep
        ),
        None,
    )
    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(), CacheAdmission[Int].bounded(1, active_error)
    )
    var installing: Effect[
        Cache[Int, Int, Int], SharedValue[Int], Environment
    ] = Cache[Int, Int, Int].make_prepared[
        Services,
        Business,
        Environment,
        type_of(loader),
        retain_services,
        make_business,
        type_of(on_capacity),
    ](
        config^, options^, storage^, on_capacity^, loader^, construction
    )
    var cache = success(run(installing, environment))
    var held: CacheKey[Int]
    try:
        held = cache.prepare_key(11)
    except preserved:
        raise Error("first physical key admission failed")
    var physical: Optional[MemoryError] = None
    try:
        _ = view.payloads.keys.reserve()
    except error:
        physical = error^
    assert_true(Bool(physical))
    var getting = cache.get[Environment](12, construction)
    var mapped = expected(run(getting, environment))
    assert_equal(mapped.with_value(number), 2000 + physical.value().code)
    assert_equal(environment.stats.value().memory_refusals.load(), 1)
    assert_equal(
        environment.stats.value().last_memory_code.load(),
        Int64(physical.value().code),
    )
    assert_equal(
        environment.stats.value().last_memory_requested.load(),
        Int64(physical.value().requested),
    )
    assert_equal(
        environment.stats.value().last_memory_available.load(),
        Int64(physical.value().available),
    )
    assert_equal(environment.stats.value().factories.load(), 0)
    _ = held^
    var retry = cache.get[Environment](12, construction)
    var value = success(run(retry, environment))
    assert_equal(value.with_value(number), 120)
    assert_equal(environment.stats.value().factories.load(), 1)
    var report = close_scope(environment)
    assert_true(not report.has_failures())


def ordinary_surface(mode: Int) raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var config = CacheConfig[Int, Int](
        CachePolicy[Int, Int].functions(
            CacheCapacity.no_retention(), equal, keep
        ),
        None,
    )
    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(), CacheAdmission[Int].bounded(1, active_error)
    )
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()

    def borrowed(
        key: Int,
    ) {var recipes^, var stats^} -> Effect[Int, Int, Business]:
        return load_number(key, recipes, stats)

    var owned_recipes = environment.recipes.try_clone()
    var owned_stats = environment.stats.try_clone()

    def owned(
        var key: EntryKey[Int],
    ) {var owned_recipes^, var owned_stats^} -> Effect[Int, Int, Business]:
        return load_number(key.value(), owned_recipes, owned_stats)

    var installing: Effect[Cache[Int, Int, Int], SharedValue[Int], Environment]
    if mode == 0:
        installing = Cache[Int, Int, Int].make[
            Services,
            Business,
            Environment,
            type_of(borrowed),
            retain_services,
            make_business,
        ](config^, borrowed^, construction)
    elif mode == 1:
        installing = Cache[Int, Int, Int].make_with_options[
            Services,
            Business,
            Environment,
            type_of(borrowed),
            retain_services,
            make_business,
        ](config^, options^, borrowed^, construction)
    elif mode == 2:
        installing = Cache[Int, Int, Int].make_with_shared_key[
            Services,
            Business,
            Environment,
            type_of(owned),
            retain_services,
            make_business,
        ](config^, options^, owned^, construction)
    elif mode == 3:
        installing = Cache[Int, Int, Int].make_with_storage[
            Services,
            Business,
            Environment,
            type_of(owned),
            retain_services,
            make_business,
        ](config^, options^, owned^, construction)
    else:
        # The policy overload preserves the borrowed-key regional storage path.
        installing = Cache[Int, Int, Int].make_borrowed_with_storage[
            Services,
            Business,
            Environment,
            type_of(borrowed),
            retain_services,
            make_business,
        ](config^.into_policy(), options^, borrowed^, construction)
    assert_equal(environment.stats.value().factories.load(), 0)
    var cache = success(run(installing, environment))
    var getting = cache.get[Environment](11, construction)
    var value = success(run(getting, environment))
    assert_equal(value.with_value(number), 110)
    assert_equal(environment.stats.value().factories.load(), 1)
    var report = close_scope(environment)
    assert_true(not report.has_failures())


def shared_prepared_surface(mode: Int) raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()

    def loader(
        var key: CacheKey[Int],
    ) {var recipes^, var stats^} -> Effect[Int, Int, Business]:
        return load_number(key.value(), recipes, stats)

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
    var config = CacheConfig[Int, Int](
        CachePolicy[Int, Int].functions(
            CacheCapacity.no_retention(), equal, keep
        ),
        None,
    )
    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(), CacheAdmission[Int].bounded(1, active_error)
    )
    var installing: Effect[Cache[Int, Int, Int], SharedValue[Int], Environment]
    if mode == 0:
        installing = Cache[Int, Int, Int].make_prepared_with_refusals[
            Services,
            Business,
            Environment,
            type_of(loader),
            retain_services,
            make_business,
        ](config^, options^, storage^, refusals^, loader^, construction)
    elif mode == 1:
        installing = Cache[Int, Int, Int].make_prepared_independent[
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
    else:
        installing = Cache[Int, Int, Int].make_prepared_with_active_refusals[
            Services,
            Business,
            Environment,
            type_of(loader),
            retain_services,
            make_business,
        ](
            config^,
            CacheTtl[Int, Int].fixed(),
            1,
            storage^,
            refusals^,
            loader^,
            construction,
        )
    assert_equal(environment.stats.value().factories.load(), 0)
    var cache = success(run(installing, environment))
    var getting = cache.get[Environment](11, construction)
    var value = success(run(getting, environment))
    assert_equal(value.with_value(number), 110)
    assert_equal(environment.stats.value().factories.load(), 1)
    var report = close_scope(environment)
    assert_true(not report.has_failures())


struct TypedRecipeFrames:
    pass


@export
def typed_storage_surface(
    on_capacity: def(MemoryError) thin -> SharedValue[Int],
    expected_capacity: Int,
    mode: Int,
    refuse: Bool,
) raises:
    # The caller supplies the exact typed policy and its preheld shared-error
    # authority. This consumer introduces no ambient allocation in that callback.
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var selected = plan.partition(
        Partition[TypedRecipeFrames](0 if refuse else 512, 8192)
    )
    var construction = EffectConstruction[SharedValue[Int], Environment](
        selected.select(RegionKey[TypedRecipeFrames]()).try_clone(), on_capacity
    )
    var config = CacheConfig[Int, Int](
        CachePolicy[Int, Int].functions(
            CacheCapacity.no_retention(), equal, keep
        ),
        None,
    )
    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(), CacheAdmission[Int].bounded(1, active_error)
    )
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()

    def borrowed(
        key: Int,
    ) {var recipes^, var stats^} -> Effect[Int, Int, Business]:
        return load_number(key, recipes, stats)

    var owned_recipes = environment.recipes.try_clone()
    var owned_stats = environment.stats.try_clone()

    def owned(
        var key: EntryKey[Int],
    ) {var owned_recipes^, var owned_stats^} -> Effect[Int, Int, Business]:
        return load_number(key.value(), owned_recipes, owned_stats)

    var installing: Effect[Cache[Int, Int, Int], SharedValue[Int], Environment]
    if mode == 0:
        installing = Cache[Int, Int, Int].make_with_storage[
            Services,
            Business,
            Environment,
            type_of(owned),
            retain_services,
            make_business,
        ](config^, options^, owned^, construction)
    elif mode == 1:
        installing = Cache[Int, Int, Int].make_borrowed_with_storage[
            Services,
            Business,
            Environment,
            type_of(borrowed),
            retain_services,
            make_business,
        ](config^, options^, borrowed^, construction)
    else:
        installing = Cache[Int, Int, Int].make_borrowed_with_storage[
            Services,
            Business,
            Environment,
            type_of(borrowed),
            retain_services,
            make_business,
        ](config^.into_policy(), options^, borrowed^, construction)
    assert_equal(environment.stats.value().factories.load(), 0)
    if refuse:
        var mapped = expected(run(installing, environment))
        assert_equal(mapped.with_value(number), expected_capacity)
        assert_equal(environment.stats.value().factories.load(), 0)
    else:
        var cache = success(run(installing, environment))
        var getting = cache.get[Environment](11, environment.recipes)
        var value = success(run(getting, environment))
        assert_equal(value.with_value(number), 110)
    var report = close_scope(environment)
    assert_true(not report.has_failures())


def main() raises:
    for mode in range(5):
        ordinary_surface(mode)
    for mode in range(3):
        shared_prepared_surface(mode)
    indexed_constructor()
    prepared_constructor()
    print(
        "Cache constructors: ordinary, selected storage, prepared and original"
        " typed refusals: PASS"
    )
