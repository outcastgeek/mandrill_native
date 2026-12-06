"""Prepared dependency caches preserve writer identity, independent quotas and scoped work."""
from std.os import abort
from std.testing import assert_equal, assert_true
from effect.cache.dependency.prepared import PreparedDependencyCache
from effect.cache.dependency.prepared_storage import (
    PreparedDependencyStorage,
    PreparedDependencyPayloadIndex,
)
from effect.cache.dependency.prepared_values import (
    PreparedDependencyPool,
    PreparedDependencyWriter,
    PreparedDependencies,
    PreparedDependencyValue,
)
from effect.cache.dependency.policy import (
    PreparedDependencyPolicy,
    DependencyEqual,
)
from effect.cache.config import (
    CacheConfig,
    CacheOptions,
    CacheLookup,
    CacheObservation,
)
from effect.cache.policy import (
    CacheCapacity,
    CachePolicy,
    CacheTtl,
    CacheAdmission,
)
from effect.cache.prepared import PreparedCacheCapacity, CacheKey
from effect.cache.entry import EntryKey
from effect.cache.errors import PreparedCacheRefusals
from effect.cache.shared import SharedValue
from effect.core.computation import Effect, _GraphState
from effect.core.outcome import (
    Outcome,
    FailureReason,
    Finalization,
    Refusal,
    Defect,
    ProviderFailure,
)
from effect.memory.storage import MemoryPlan, MemoryError
from effect.runtime.poll import RunContext
from effect.pool.resource import PoolEndStatus
from support import (
    Domain,
    Payload,
    Written,
    Services,
    Business,
    Environment,
    make_environment,
    retain_services,
    make_business,
    load_writer,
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

comptime Value = PreparedDependencyValue[Payload, Int]
comptime Cache = PreparedDependencyCache[Int, Int, Payload, Int]


def keep_domain(error: Domain) -> Bool:
    return error.with_load(keep).or_else(False)


def active_error() -> Domain:
    return Domain.active_capacity(1)


def policy(
    retention: CacheCapacity,
) raises MemoryError -> PreparedDependencyPolicy[Int, Int, Payload, Int]:
    return PreparedDependencyPolicy[Int, Int, Payload, Int](
        CacheConfig[Int, Domain](
            CachePolicy[Int, Domain].functions(retention, equal, keep_domain),
            None,
        ),
        CacheOptions[Value, Domain](
            CacheTtl[Value, Domain].fixed(),
            CacheAdmission[Domain].bounded(1, active_error),
        ),
        DependencyEqual[Int].functions(equal),
    )


@fieldwise_init
struct Refusals(Movable):
    var memory: SharedValue[Domain]
    var active: SharedValue[Domain]


def memory_refusal(
    capture: Refusals, error: MemoryError
) -> SharedValue[Domain]:
    try:
        return capture.memory.try_clone()
    except:
        abort()


def active_refusal(capture: Refusals) -> SharedValue[Domain]:
    try:
        return capture.active.try_clone()
    except:
        abort()


def new_cache(
    plan: MemoryPlan,
    mut environment: Environment,
    retained: Bool = True,
    mode: Int = 0,
    values: Int = 4,
    dependency_slots: Int = 4,
    logical_width: Bool = False,
    substitute_writer: Bool = False,
) raises -> Cache:
    var construction = environment.recipes.try_clone()
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()
    var replacement_pool: Optional[PreparedDependencyPool[Int]] = None
    if substitute_writer:
        replacement_pool = PreparedDependencyPool[Int].prepare(plan, 1, 2)

    def loader(
        var key: CacheKey[Int], var writer: PreparedDependencyWriter[Int]
    ) {var recipes^, var stats^, var replacement_pool^} -> Effect[
        Written, Int, Business
    ]:
        if key.value() == 88 and replacement_pool:
            try:
                var other = replacement_pool.value().try_writer()
                _ = writer^
                return load_writer(key.value(), other^, recipes, stats)
            except error:
                return Effect[Written, Int, Business].refused(error^)
        return load_writer(key.value(), writer^, recipes, stats)

    var retention = (
        CacheCapacity.bounded(2) if retained
        and mode != 2 else CacheCapacity.no_retention()
    )
    var capacity = PreparedCacheCapacity(
        retention, 1, 4, 4, 4, 16, 8, 4, 16, 8, 4, 1
    )
    var demand = Cache.loader_demand_for[
        Services, Business, type_of(loader), make_business
    ]()
    var storage = PreparedDependencyStorage[Int, Int, Payload, Int].prepare(
        plan, capacity, values, demand
    )
    var pool = PreparedDependencyPool[Int].prepare(plan, dependency_slots, 2)
    if logical_width:
        pool = pool^.with_logical_width_errors()
    var selected = policy(retention)
    if mode == 0:
        return success(
            run(
                Cache.make_prepared[
                    Services,
                    Business,
                    Environment,
                    type_of(loader),
                    retain_services,
                    make_business,
                ](selected^, storage^, pool^, loader^, construction),
                environment,
            )
        )
    var refusals = PreparedCacheRefusals[Domain].captured[
        Refusals, memory_refusal, active_refusal
    ](
        Refusals(
            SharedValue[Domain].prepare(
                environment.frames,
                Domain.memory(MemoryError(MemoryError.NoSlot)),
            ),
            SharedValue[Domain].prepare(
                environment.frames, Domain.active_capacity(1)
            ),
        ),
        construction,
    )
    if mode == 1:
        return success(
            run(
                Cache.make_prepared_with_refusals[
                    Services,
                    Business,
                    Environment,
                    type_of(loader),
                    retain_services,
                    make_business,
                ](selected^, storage^, pool^, refusals^, loader^, construction),
                environment,
            )
        )
    return success(
        run(
            Cache.make_prepared_independent[
                Services,
                Business,
                Environment,
                type_of(loader),
                retain_services,
                make_business,
            ](selected^, storage^, pool^, refusals^, loader^, construction),
            environment,
        )
    )


def value_number(value: Value) -> Int:
    return value.value.with_value(payload_number)


def dependency_number(value: Value) -> Int:
    return value.dependencies.as_span()[0]


def clone_payload(value: Value) -> Outcome[SharedValue[Payload], MemoryError]:
    try:
        return Outcome[SharedValue[Payload], MemoryError].success(
            value.value.try_clone()
        )
    except error:
        return Outcome[SharedValue[Payload], MemoryError].failure(error^)


def clone_dependencies(
    value: Value,
) -> Outcome[PreparedDependencies[Int], MemoryError]:
    try:
        return Outcome[PreparedDependencies[Int], MemoryError].success(
            value.dependencies.try_clone()
        )
    except error:
        return Outcome[PreparedDependencies[Int], MemoryError].failure(error^)


def memory_code(error: Domain) -> Int:
    return error.memory_error().value().code


def retained_and_writers() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(plan, environment)
    var alias = cache.try_clone()
    assert_equal(environment.stats.value().factories.load(), 0)
    assert_true(
        not success(
            run(cache.try_get[Environment](1, construction), environment)
        )
    )
    var query = cache.get_observed[Environment](1, construction)
    var first = success(run(query, environment))
    var again = success(run(query, environment))
    assert_equal(first.observation.code, CacheObservation.Loaded)
    assert_equal(again.observation.code, CacheObservation.Retained)
    assert_true(first.value.same_value(again.value))
    assert_equal(first.value.with_value(value_number), 10)
    assert_equal(first.value.with_value(dependency_number), 10)
    var width = cache.dependency_capacity_error(2, 3)
    assert_equal(
        width.with_value(error_facts), (Domain.DependencyCapacity, 2, 3)
    )
    _ = width^
    var writer = cache.try_writer()
    writer.push(70)
    var replacing = alias.set[Environment](
        7, Payload(77), writer^, construction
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
    assert_equal(replacement.with_value(value_number), 77)
    assert_equal(replacement.with_value(dependency_number), 70)
    var foreign = PreparedDependencyPool[Int].prepare(plan, 1, 2)
    var foreign_writer = foreign.try_writer()
    foreign_writer.push(80)
    var rejected = cache.set[Environment](
        7, Payload(88), foreign_writer^, construction
    )
    var refusal = expected(run(rejected, environment))
    assert_equal(
        refusal.with_value(memory_code), MemoryError.UnsupportedRunContract
    )
    var still = success(
        run(cache.get[Environment](7, construction), environment)
    )
    assert_true(still.same_value(replacement))
    _ = success(
        run(alias.invalidate[Environment](7, construction), environment)
    )
    assert_true(
        not success(
            run(cache.try_get[Environment](7, construction), environment)
        )
    )
    _ = success(run(cache.clear[Environment](construction), environment))
    assert_equal(first.value.with_value(value_number), 10)
    assert_true(
        success(
            run(cache.shutdown[Environment](construction), environment)
        ).is_clean()
    )
    assert_true(not close_scope(environment).has_failures())


def independent_payload_quota() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(plan, environment, False, 0, 1, 1)
    var first = success(
        run(cache.get[Environment](1, construction), environment)
    )
    var payload = first.with_value(clone_payload)
    var escaped: SharedValue[Payload]
    try:
        escaped = payload^.take()
    except:
        raise Error("payload retention failed")
    _ = first^
    var denied = expected(
        run(cache.get[Environment](2, construction), environment)
    )
    assert_equal(denied.with_value(memory_code), MemoryError.NoSlot)
    assert_equal(environment.stats.value().factories.load(), 1)
    assert_equal(escaped.with_value(payload_number), 10)
    _ = escaped^
    var second = success(
        run(cache.get[Environment](2, construction), environment)
    )
    var dependencies = second.with_value(clone_dependencies)
    var retained: PreparedDependencies[Int]
    try:
        retained = dependencies^.take()
    except:
        raise Error("dependency retention failed")
    _ = second^
    var writer_refused = False
    try:
        _ = cache.try_writer()
    except error:
        writer_refused = error.code == MemoryError.NoSlot
    assert_true(writer_refused)
    assert_equal(retained.as_slice()[0], 20)
    _ = retained^
    var recovered = cache.try_writer()
    recovered.push(30)
    _ = recovered^
    assert_equal(environment.stats.value().factories.load(), 2)
    assert_true(not close_scope(environment).has_failures())


def ignored_overflow_and_shared_refusals() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(plan, environment, False, 1, 2, 2, True)
    for _ in range(2):
        var width = expected(
            run(cache.get[Environment](99, construction), environment)
        )
        assert_equal(
            width.with_value(error_facts), (Domain.DependencyCapacity, 2, 3)
        )
    assert_equal(environment.stats.value().factories.load(), 2)
    assert_true(not close_scope(environment).has_failures())


def independent_shutdown_drains() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(plan, environment, False, 2)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var query = cache.get[Environment](4, construction)
    var state = _GraphState[
        SharedValue[Value], SharedValue[Domain], Environment
    ]()
    var context = RunContext()
    while environment.stats.value().loads.load() == 0:
        assert_true(not state._unsafe_poll(query, environment, context))
    var ending = cache.shutdown[Environment](construction)
    var end_state = _GraphState[
        PoolEndStatus, SharedValue[Domain], Environment
    ]()
    var end_context = RunContext()
    var early = end_state._unsafe_poll(ending, environment, end_context)
    assert_true(not early)
    assert_equal(environment.stats.value().interrupts.load(), 0)
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    var ready: Optional[
        Outcome[SharedValue[Value], FailureReason[SharedValue[Domain]]]
    ] = None
    while not ready:
        ready = state._unsafe_poll(query, environment, context)
    var result = success(ready.take())
    assert_equal(result.with_value(value_number), 40)
    var closed: Optional[
        Outcome[PoolEndStatus, FailureReason[SharedValue[Domain]]]
    ] = None
    while not closed:
        closed = end_state._unsafe_poll(ending, environment, end_context)
    _ = success(closed.take())
    assert_equal(environment.stats.value().interrupts.load(), 0)
    assert_true(not close_scope(environment).has_failures())


def independent_observer_loss() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(plan, environment, False, 2, 1, 1)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var recipe = cache.get[Environment](5, construction)
    var state = _GraphState[
        SharedValue[Value], SharedValue[Domain], Environment
    ]()
    var context = RunContext()
    while environment.stats.value().loads.load() == 0:
        assert_true(not state._unsafe_poll(recipe, environment, context))
    # Supported graph-owner loss joins the independent accepted producer.
    _ = state^
    assert_true(environment.stats.value().interrupts.load() > 0)
    var returned = cache.try_writer()
    _ = returned^
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    var retried = success(run(recipe, environment))
    assert_equal(retried.with_value(value_number), 50)
    assert_equal(environment.stats.value().factories.load(), 2)
    assert_true(not close_scope(environment).has_failures())


def protected_cleanup_mapping() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(plan, environment, False, 0, 1, 1)
    var recipe = cache.get[Environment](42, construction)
    var outcome = run(recipe, environment)
    var details: Finalization[SharedValue[Domain]]
    try:
        _ = outcome^.take()
        raise FailureReason[SharedValue[Domain]].interrupted()
    except reason:
        try:
            details = reason^.take_finalization()
        except preserved:
            raise Error("expected retained loader cleanup failure")
    assert_true(details.primary.is_success())
    assert_equal(details.cleanups.count(), 1)
    var cleanup = details.cleanups.pop()
    assert_equal(
        cleanup.value().visit(
            lambda (error: SharedValue[Domain]) -> Int: error.with_value(
                error_load
            ),
            lambda (error: Defect) -> Int: -1,
            lambda () -> Int: -2,
            lambda (error: Refusal) -> Int: -3,
            lambda (error: ProviderFailure) -> Int: -4,
        ),
        83,
    )
    _ = cleanup^
    _ = details^
    var writer = cache.try_writer()
    _ = writer^
    var recovered = success(
        run(cache.get[Environment](1, construction), environment)
    )
    assert_equal(recovered.with_value(value_number), 10)
    var report = close_scope(environment)
    _ = report^


def returned_writer_identity() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(plan, environment, False, 0, 1, 1, False, True)
    var wrong = expected(
        run(cache.get[Environment](88, construction), environment)
    )
    assert_equal(
        wrong.with_value(memory_code), MemoryError.UnsupportedRunContract
    )
    var recovered = success(
        run(cache.get[Environment](1, construction), environment)
    )
    assert_equal(recovered.with_value(value_number), 10)
    assert_equal(environment.stats.value().factories.load(), 2)
    assert_true(not close_scope(environment).has_failures())


def main() raises:
    retained_and_writers()
    independent_payload_quota()
    ignored_overflow_and_shared_refusals()
    independent_shutdown_drains()
    independent_observer_loss()
    protected_cleanup_mapping()
    returned_writer_identity()
    print(
        "DependencyCache prepared writers, quota ownership, refusal and"
        " independent drain: PASS"
    )
