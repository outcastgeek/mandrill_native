"""Cache policies and integrated lookup/lifecycle behavior."""
from effect.cache.policy import (
    CacheCapacity,
    CachePolicy,
    CacheTtl,
    CacheAdmission,
)
from effect.cache.config import CacheConfig, CacheOptions
from effect.core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    LibraryDefect,
    Refusal,
    ProviderFailure,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.time.schedule import Duration
from std.testing import assert_equal, assert_true
from raw_effect import main as raw_effect_contract
from constructors import main as typed_constructor_contract
from abandonment import main as scope_abandonment_contract
from typed_errors import main as typed_error_contract
from regional import main as regional_contract
from independent import main as independent_contract
from context import main as context_contract
from maintenance import main as maintenance_contract
from effect import (
    Cache,
    CacheCapture,
    PreparedCacheStorage as PublicCacheStorage,
)
from support import (
    Services,
    Business,
    Environment,
    MoveKey,
    MoveValue,
    RefusalCapture,
    memory_refusal,
    active_refusal,
    equal_move,
    retain_services,
    make_business,
    make_environment,
    close_scope,
    load,
    load_number,
    load_move,
    run,
    success,
    expected,
)
from effect.cache.entry import EntryKey
from effect.core.computation import Effect, _GraphState
from effect.core.defect import DefectKind
from effect.cache.construction import _Made, _RejectionJoin
from effect.cache.construction import (
    make_with_options,
    make_with_shared_key,
    make_prepared_with_refusals,
    prepared_loader_demand_for,
)
from effect.cache.prepared import CacheKey, PreparedCacheCapacity
from effect.cache.errors import PreparedCacheRefusals
from effect.cache.lookup import get, get_observed, try_get
from effect.cache.config import CacheObservation, CacheLookup
from effect.runtime.poll import RunContext, PendingOperation
from effect.scope.shared import SharedScope
from effect.scope.owner import ScopeOwner
from std.atomic import Atomic
from effect.pool.resource import PoolEndStatus
from effect.cache.shared import SharedValue
from effect.memory.storage import MemoryPlan
from effect.core.outcome import PrimaryOutcome


def equal(left: Int, right: Int) -> Bool:
    return left == right


def keep(error: Int) -> Bool:
    return error > 0


def capacity_error() -> Int:
    return 71


def number(value: Int) -> Int:
    return value


def new_cache(
    mut environment: Environment,
    capacity: CacheCapacity,
    var ttl: CacheTtl[Int, Int],
    var admission: CacheAdmission[Int],
) raises -> Cache[Int, Int, Int]:
    var construction = environment.recipes.try_clone()
    var policy = CachePolicy[Int, Int].functions(capacity, equal, keep)
    var config = CacheConfig[Int, Int](policy^, None)
    var options = CacheOptions[Int, Int](ttl^, admission^)
    var recipe_owner = environment.recipes.try_clone()
    var stat_owner = environment.stats.try_clone()

    def loader(
        var key: EntryKey[Int],
    ) {var recipe_owner^, var stat_owner^} -> Effect[Int, Int, Business]:
        return load(key, recipe_owner, stat_owner)

    var installing = Cache[Int, Int, Int].make_with_shared_key[
        Services,
        Business,
        Environment,
        type_of(loader),
        retain_services,
        make_business,
    ](config^, options^, loader^, construction)
    return success(run(installing, environment))


def keep_even(error: Int) -> Bool:
    return error % 2 == 0


def dynamic_ttl(
    outcome: Outcome[Int, FailureReason[Int]]
) -> Outcome[Optional[Duration], Defect]:
    if outcome.visit(
        lambda (value: Int) -> Bool: value == 990,
        lambda (reason: FailureReason[Int]) -> Bool: False,
    ):
        return Outcome[Optional[Duration], Defect].failure(
            Defect.library(LibraryDefect.MissingInterpreterOutcome)
        )
    return Outcome[Optional[Duration], Defect].success(
        Duration.from_milliseconds(UInt64(10 if outcome.is_success() else 2))
    )


def terminal_report[
    A: Movable & Deinitable
](
    var outcome: Outcome[A, FailureReason[SharedValue[Int]]]
) raises -> Finalization[SharedValue[Int]]:
    try:
        _ = outcome^.take()
    except reason:
        try:
            return reason^.take_finalization()
        except preserved:
            raise Error("expected finalization")
    raise Error("expected compound outcome")


def integrated_expiry() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var policy = CachePolicy[Int, Int].functions(
        CacheCapacity.bounded(2), equal, keep_even
    )
    var config = CacheConfig[Int, Int](policy^, Duration.from_milliseconds(99))
    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].outcome(dynamic_ttl), CacheAdmission[Int].unbounded()
    )
    var recipe_owner = environment.recipes.try_clone()
    var stat_owner = environment.stats.try_clone()

    def loader(
        key: Int,
    ) {var recipe_owner^, var stat_owner^} -> Effect[Int, Int, Business]:
        return load_number(key, recipe_owner, stat_owner)

    var installing = make_with_options[
        Int,
        Int,
        Int,
        Services,
        Business,
        Environment,
        type_of(loader),
        retain_services,
        make_business,
    ](config^, options^, loader^, construction)
    var cache = success(run(installing, environment))
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var recipe = get_observed[Int, Int, Int, Environment](
        cache, 1, construction
    )
    var state = _GraphState[CacheLookup[Int], SharedValue[Int], Environment]()
    var context = RunContext()
    while environment.stats.value().loads.load() == 0:
        var pending = state._unsafe_poll(recipe, environment, context)
        assert_true(not pending)
    environment.stats._unsafe_mut_pointer()[].now_ms.store(100)
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    var completed: Optional[
        Outcome[CacheLookup[Int], FailureReason[SharedValue[Int]]]
    ] = None
    while not completed:
        completed = state._unsafe_poll(recipe, environment, context)
    var first = success(completed.take())
    assert_equal(first.observation.code, CacheObservation.Loaded)
    environment.stats._unsafe_mut_pointer()[].now_ms.store(109)
    var retained = success(run(recipe, environment))
    assert_equal(retained.observation.code, CacheObservation.Retained)
    assert_true(first.value.same_value(retained.value))
    environment.stats._unsafe_mut_pointer()[].now_ms.store(110)
    var expired = success(run(recipe, environment))
    assert_equal(expired.observation.code, CacheObservation.Loaded)
    assert_true(not first.value.same_value(expired.value))
    assert_equal(environment.stats.value().factories.load(), 2)
    var rejected_error = get[Int, Int, Int, Environment](
        cache, -17, construction
    )
    _ = expected(run(rejected_error, environment))
    _ = expected(run(rejected_error, environment))
    assert_equal(environment.stats.value().factories.load(), 4)
    environment.stats._unsafe_mut_pointer()[].now_ms.store(200)
    var accepted_error = get[Int, Int, Int, Environment](
        cache, -18, construction
    )
    var original = expected(run(accepted_error, environment))
    environment.stats._unsafe_mut_pointer()[].now_ms.store(201)
    var reused = expected(run(accepted_error, environment))
    assert_true(original.same_value(reused))
    environment.stats._unsafe_mut_pointer()[].now_ms.store(202)
    _ = expected(run(accepted_error, environment))
    assert_equal(environment.stats.value().factories.load(), 6)
    var ttl_defect = get[Int, Int, Int, Environment](cache, 99, construction)
    var failed = terminal_report(run(ttl_defect, environment))
    assert_true(failed.primary.is_success())
    assert_equal(failed.cleanups.count(), 1)
    _ = failed^
    var report = close_scope(environment)
    assert_true(not report.has_failures())


def was_interrupted[
    A: Movable & Deinitable
](var outcome: Outcome[A, FailureReason[SharedValue[Int]]]) -> Bool:
    try:
        _ = outcome^.take()
    except reason:
        return reason.visit(
            lambda (value: SharedValue[Int]) -> Bool: False,
            lambda (value: Refusal) -> Bool: False,
            lambda () -> Bool: True,
            lambda (value: ProviderFailure) -> Bool: False,
            lambda (value: Defect) -> Bool: False,
            lambda (value: Finalization[SharedValue[Int]]) -> Bool: False,
        )
    return False


def integrated_sharing() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(
        environment,
        CacheCapacity.bounded(2),
        CacheTtl[Int, Int].fixed(),
        CacheAdmission[Int].bounded(1, capacity_error),
    )
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var first_recipe = get_observed[Int, Int, Int, Environment](
        cache, 4, construction
    )
    var first_state = _GraphState[
        CacheLookup[Int], SharedValue[Int], Environment
    ]()
    var first_context = RunContext()
    while environment.stats.value().factories.load() == 0:
        var pending = first_state._unsafe_poll(
            first_recipe, environment, first_context
        )
        assert_true(not pending)
    var shared_recipe = get_observed[Int, Int, Int, Environment](
        cache, 4, construction
    )
    var shared_state = _GraphState[
        CacheLookup[Int], SharedValue[Int], Environment
    ]()
    var shared_context = RunContext()
    var pending = shared_state._unsafe_poll(
        shared_recipe, environment, shared_context
    )
    assert_true(not pending)
    var refused_recipe = get[Int, Int, Int, Environment](cache, 5, construction)
    var refused = expected(run(refused_recipe, environment))
    assert_equal(refused.with_value(number), 71)
    assert_equal(environment.stats.value().factories.load(), 1)
    first_context.cancellation_requested = True
    var cancelled: Optional[
        Outcome[CacheLookup[Int], FailureReason[SharedValue[Int]]]
    ] = None
    while not cancelled:
        cancelled = first_state._unsafe_poll(
            first_recipe, environment, first_context
        )
    assert_true(was_interrupted(cancelled.take()))
    assert_equal(environment.stats.value().interrupts.load(), 0)
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    var completed: Optional[
        Outcome[CacheLookup[Int], FailureReason[SharedValue[Int]]]
    ] = None
    while not completed:
        completed = shared_state._unsafe_poll(
            shared_recipe, environment, shared_context
        )
    var shared = success(completed.take())
    assert_equal(shared.observation.code, CacheObservation.Shared)
    assert_equal(shared.value.with_value(number), 40)
    assert_equal(environment.stats.value().loads.load(), 1)
    assert_equal(environment.stats.value().factories.load(), 1)
    var report = close_scope(environment)
    assert_true(not report.has_failures())


def integrated_prepared() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan, 128)
    var construction = environment.recipes.try_clone()
    var recipe_owner = environment.recipes.try_clone()
    var stat_owner = environment.stats.try_clone()

    def loader(
        var key: CacheKey[Int],
    ) {var recipe_owner^, var stat_owner^} -> Effect[Int, Int, Business]:
        return load_number(key.value(), recipe_owner, stat_owner)

    var demand = prepared_loader_demand_for[
        Int, Int, Int, Services, Business, type_of(loader), make_business
    ]()
    var capacity = PreparedCacheCapacity(
        CacheCapacity.no_retention(), 1, 2, 2, 2, 2, 2, 1, 2, 4, 2, 0
    )
    var before = plan.assigned()
    var storage = PublicCacheStorage[Int, Int, Int].prepare(
        plan, capacity, demand
    )
    assert_equal(
        plan.assigned() - before,
        PublicCacheStorage[Int, Int, Int].storage_bytes(capacity, demand),
    )
    var view = storage.try_clone()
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
        CacheTtl[Int, Int].fixed(),
        CacheAdmission[Int].bounded(1, capacity_error),
    )
    var installing = make_prepared_with_refusals[
        Int,
        Int,
        Int,
        Services,
        Business,
        Environment,
        type_of(loader),
        retain_services,
        make_business,
    ](config^, options^, storage^, refusals^, loader^, construction)
    assert_equal(environment.stats.value().factories.load(), 0)
    var cache = success(run(installing, environment))
    var pressure = List[Cache[Int, Int, Int]]()
    var owner_refused: Bool
    while True:
        try:
            pressure.append(cache.try_clone())
        except error:
            owner_refused = error.code == MemoryError.OwnerLimit
            break
    assert_true(owner_refused)
    var captured = CacheCapture[Int, Int, Int].new(cache)
    var copied_capture = captured.try_clone()
    assert_equal(environment.stats.value().memory_refusals.load(), 0)
    pressure.clear()
    var available = cache.try_clone()
    _ = available^
    var original_refusal = expected(captured.retained_exit())
    var copied_refusal = expected(copied_capture.retained_exit())
    assert_equal(original_refusal.with_value(number), 1003)
    assert_true(original_refusal.same_value(copied_refusal))
    assert_equal(
        environment.stats.value().last_memory_code.load(),
        Int64(MemoryError.OwnerLimit),
    )
    var memory_baseline = environment.stats.value().memory_refusals.load()
    var first_key: CacheKey[Int]
    var second_key: CacheKey[Int]
    try:
        first_key = cache.prepare_key(1)
        second_key = cache.prepare_key(2)
    except preserved:
        raise Error("key admission failed")
    var refused_key = False
    try:
        _ = cache.prepare_key(3)
    except preserved:
        var error, original = preserved^
        assert_equal(error.code, MemoryError.NoSlot)
        assert_equal(original, 3)
        refused_key = True
    assert_true(refused_key)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var first_recipe = cache.get_prepared[Environment](
        first_key.try_clone(), construction
    )
    var second_recipe = cache.get_prepared[Environment](
        second_key.try_clone(), construction
    )
    var state = _GraphState[SharedValue[Int], SharedValue[Int], Environment]()
    var context = RunContext()
    while environment.stats.value().factories.load() == 0:
        var pending = state._unsafe_poll(first_recipe, environment, context)
        assert_true(not pending)
    var active = expected(run(second_recipe, environment))
    assert_equal(active.with_value(number), 71)
    assert_equal(environment.stats.value().active_refusals.load(), 1)
    assert_equal(
        environment.stats.value().memory_refusals.load(), memory_baseline
    )
    assert_equal(environment.stats.value().factories.load(), 1)
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    var completed: Optional[
        Outcome[SharedValue[Int], FailureReason[SharedValue[Int]]]
    ] = None
    while not completed:
        completed = state._unsafe_poll(first_recipe, environment, context)
    var escaped = success(completed.take())
    var alias = escaped.try_clone()
    assert_equal(view.payloads.outcomes.values._memory.usage().active, 1)
    var physical = expected(run(second_recipe, environment))
    assert_equal(physical.with_value(number), 1003)
    assert_equal(
        environment.stats.value().last_memory_code.load(),
        Int64(MemoryError.NoSlot),
    )
    assert_equal(environment.stats.value().factories.load(), 1)
    assert_equal(escaped.with_value(number), 10)
    _ = escaped^
    assert_equal(view.payloads.outcomes.values._memory.usage().active, 1)
    assert_equal(alias.with_value(number), 10)
    _ = alias^
    var recovered = success(run(second_recipe, environment))
    assert_equal(recovered.with_value(number), 20)
    assert_equal(environment.stats.value().factories.load(), 2)
    var peek = cache.try_get_prepared[Environment](
        second_key.try_clone(), construction
    )
    assert_true(not success(run(peek, environment)))
    assert_equal(environment.stats.value().factories.load(), 2)
    var invalidating = cache.invalidate_prepared[Environment](
        second_key.try_clone(), construction
    )
    assert_equal(recovered.with_value(number), 20)
    _ = success(run(invalidating, environment))
    assert_equal(environment.stats.value().factories.load(), 2)
    assert_equal(recovered.with_value(number), 20)
    var report = close_scope(environment)
    assert_true(not report.has_failures())
    assert_equal(recovered.with_value(number), 20)
    _ = recovered^
    assert_equal(view.payloads.outcomes.values._memory.usage().active, 0)


def integrated_lifecycle() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(
        environment,
        CacheCapacity.bounded(2),
        CacheTtl[Int, Int].fixed(),
        CacheAdmission[Int].unbounded(),
    )
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var old_recipe = cache.get[Environment](7, construction)
    var old_state = _GraphState[
        SharedValue[Int], SharedValue[Int], Environment
    ]()
    var old_context = RunContext()
    while environment.stats.value().loads.load() == 0:
        var pending = old_state._unsafe_poll(
            old_recipe, environment, old_context
        )
        assert_true(not pending)
    var replacing = cache.set[Environment](7, 77, construction)
    assert_equal(environment.stats.value().factories.load(), 1)
    _ = success(run(replacing, environment))
    var old_result: Optional[
        Outcome[SharedValue[Int], FailureReason[SharedValue[Int]]]
    ] = None
    while not old_result:
        old_result = old_state._unsafe_poll(
            old_recipe, environment, old_context
        )
    assert_true(was_interrupted(old_result.take()))
    var current_recipe = cache.get[Environment](7, construction)
    var replacement = success(run(current_recipe, environment))
    assert_equal(replacement.with_value(number), 77)
    assert_equal(environment.stats.value().factories.load(), 1)
    assert_true(environment.stats.value().interrupts.load() > 0)
    var invalidating = cache.invalidate[Environment](7, construction)
    var peek = cache.try_get[Environment](7, construction)
    assert_true(Bool(success(run(peek, environment))))
    _ = success(run(invalidating, environment))
    assert_true(not success(run(peek, environment)))
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    var reloaded = success(run(current_recipe, environment))
    assert_equal(reloaded.with_value(number), 70)
    var clearing = cache.clear[Environment](construction)
    assert_true(Bool(success(run(peek, environment))))
    _ = success(run(clearing, environment))
    assert_true(not success(run(peek, environment)))
    assert_true(not cache.is_closed())
    assert_equal(replacement.with_value(number), 77)
    var after_clear = success(run(current_recipe, environment))
    assert_equal(after_clear.with_value(number), 70)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var active_recipe = cache.get[Environment](9, construction)
    var active_state = _GraphState[
        SharedValue[Int], SharedValue[Int], Environment
    ]()
    var active_context = RunContext()
    var before = environment.stats.value().factories.load()
    while environment.stats.value().factories.load() == before:
        var pending = active_state._unsafe_poll(
            active_recipe, environment, active_context
        )
        assert_true(not pending)
    var ending = cache.shutdown[Environment](construction)
    var also_ending = cache.shutdown[Environment](construction)
    var first_state = _GraphState[
        PoolEndStatus, SharedValue[Int], Environment
    ]()
    var second_state = _GraphState[
        PoolEndStatus, SharedValue[Int], Environment
    ]()
    var first_context = RunContext()
    var second_context = RunContext()
    var first_end = first_state._unsafe_poll(ending, environment, first_context)
    var second_end = second_state._unsafe_poll(
        also_ending, environment, second_context
    )
    while not first_end or not second_end:
        if not first_end:
            first_end = first_state._unsafe_poll(
                ending, environment, first_context
            )
        if not second_end:
            second_end = second_state._unsafe_poll(
                also_ending, environment, second_context
            )
    assert_true(success(first_end.take()).is_clean())
    assert_true(success(second_end.take()).is_clean())
    assert_true(cache.is_closed())
    _ = success(run(cache.clear[Environment](construction), environment))
    _ = success(
        run(cache.invalidate[Environment](7, construction), environment)
    )
    var interrupted: Optional[
        Outcome[SharedValue[Int], FailureReason[SharedValue[Int]]]
    ] = None
    while not interrupted:
        interrupted = active_state._unsafe_poll(
            active_recipe, environment, active_context
        )
    assert_true(was_interrupted(interrupted.take()))
    var closed = run(current_recipe, environment)
    assert_true(not closed.is_success())
    assert_equal(environment.stats.value().factories.load(), before + 1)
    var report = close_scope(environment)
    assert_true(not report.has_failures())


def integrated_move_only() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var config = CacheConfig[MoveKey, Int](
        CachePolicy[MoveKey, Int].functions(
            CacheCapacity.bounded(1), equal_move, keep
        ),
        None,
    )
    var options = CacheOptions[MoveValue, Int](
        CacheTtl[MoveValue, Int].fixed(), CacheAdmission[Int].unbounded()
    )
    var recipe_owner = environment.recipes.try_clone()
    var stat_owner = environment.stats.try_clone()

    def loader(
        var key: EntryKey[MoveKey],
    ) {var recipe_owner^, var stat_owner^} -> Effect[MoveValue, Int, Business]:
        return load_move(key, recipe_owner, stat_owner)

    var installing = Cache[MoveKey, MoveValue, Int].make_with_shared_key[
        Services,
        Business,
        Environment,
        type_of(loader),
        retain_services,
        make_business,
    ](config^, options^, loader^, construction)
    var cache = success(run(installing, environment))
    var recipe = cache.get[Environment](MoveKey(7), construction)
    var first = success(run(recipe, environment))
    var second = success(run(recipe, environment))
    assert_true(first.same_value(second))
    assert_equal(
        first.with_value(lambda (value: MoveValue) -> Int: value.number), 70
    )
    assert_equal(environment.stats.value().factories.load(), 1)
    var replacing = cache.set[Environment](
        MoveKey(7), MoveValue(77), construction
    )
    _ = success(run(replacing, environment))
    var replaced = success(run(recipe, environment))
    assert_equal(
        replaced.with_value(lambda (value: MoveValue) -> Int: value.number), 77
    )
    assert_equal(
        first.with_value(lambda (value: MoveValue) -> Int: value.number), 70
    )
    var report = close_scope(environment)
    assert_true(not report.has_failures())


def closed_scope_construction() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var report = close_scope(environment)
    assert_true(not report.has_failures())
    var construction = environment.recipes.try_clone()
    var config = CacheConfig[Int, Int](
        CachePolicy[Int, Int].functions(CacheCapacity.bounded(1), equal, keep),
        None,
    )
    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(), CacheAdmission[Int].unbounded()
    )
    var recipe_owner = environment.recipes.try_clone()
    var stat_owner = environment.stats.try_clone()

    def loader(
        var key: EntryKey[Int],
    ) {var recipe_owner^, var stat_owner^} -> Effect[Int, Int, Business]:
        return load(key, recipe_owner, stat_owner)

    var installing = Cache[Int, Int, Int].make_with_shared_key[
        Services,
        Business,
        Environment,
        type_of(loader),
        retain_services,
        make_business,
    ](config^, options^, loader^, construction)
    var result = run(installing, environment)
    var closed = False
    try:
        _ = result^.take()
    except reason:
        try:
            var defect = reason^.take_defect()
            closed = defect.kind() == DefectKind.Library(
                LibraryDefect.ScopeRegistrationClosed
            )
        except other:
            pass
    assert_true(closed)
    assert_equal(environment.stats.value().factories.load(), 0)


def integrated_lookup() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var policy = CachePolicy[Int, Int].functions(
        CacheCapacity.bounded(2), equal, keep
    )
    var config = CacheConfig[Int, Int](policy^, None)
    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(), CacheAdmission[Int].unbounded()
    )
    var recipe_owner = environment.recipes.try_clone()
    var stat_owner = environment.stats.try_clone()

    def loader(
        var key: EntryKey[Int],
    ) {var recipe_owner^, var stat_owner^} -> Effect[Int, Int, Business]:
        return load(key, recipe_owner, stat_owner)

    var installing = make_with_shared_key[
        Int,
        Int,
        Int,
        Services,
        Business,
        Environment,
        type_of(loader),
        retain_services,
        make_business,
    ](config^, options^, loader^, construction)
    assert_equal(environment.stats.value().factories.load(), 0)
    var cache = success(run(installing, environment))
    assert_equal(environment.stats.value().factories.load(), 0)
    var absent_recipe = try_get[Int, Int, Int, Environment](
        cache, 1, construction
    )
    var absent = success(run(absent_recipe, environment))
    assert_true(not absent)
    assert_equal(environment.stats.value().factories.load(), 0)
    var lookup = get_observed[Int, Int, Int, Environment](
        cache, 1, construction
    )
    assert_equal(environment.stats.value().factories.load(), 0)
    var first = success(run(lookup, environment))
    assert_equal(first.observation.code, CacheObservation.Loaded)
    assert_equal(first.value.with_value(number), 10)
    var again = success(run(lookup, environment))
    assert_equal(again.observation.code, CacheObservation.Retained)
    assert_true(first.value.same_value(again.value))
    assert_equal(environment.stats.value().factories.load(), 1)
    var second_recipe = get[Int, Int, Int, Environment](cache, 2, construction)
    var second = success(run(second_recipe, environment))
    assert_equal(second.with_value(number), 20)
    _ = success(run(lookup, environment))
    var third_recipe = get[Int, Int, Int, Environment](cache, 3, construction)
    var third = success(run(third_recipe, environment))
    assert_equal(third.with_value(number), 30)
    var missing_recipe = try_get[Int, Int, Int, Environment](
        cache, 2, construction
    )
    var evicted = success(run(missing_recipe, environment))
    assert_true(not evicted)
    var retained = success(run(absent_recipe, environment))
    assert_true(Bool(retained))
    assert_true(first.value.same_value(retained.value()))
    assert_equal(second.with_value(number), 20)
    assert_equal(environment.stats.value().factories.load(), 3)
    var failed_recipe = get[Int, Int, Int, Environment](
        cache, -17, construction
    )
    var failed = expected(run(failed_recipe, environment))
    var repeated = expected(run(failed_recipe, environment))
    assert_equal(failed.with_value(number), 17)
    assert_true(failed.same_value(repeated))
    var failed_peek = try_get[Int, Int, Int, Environment](
        cache, -17, construction
    )
    assert_true(not success(run(failed_peek, environment)))
    assert_equal(environment.stats.value().factories.load(), 4)
    var report = close_scope(environment)
    assert_true(not report.has_failures())


@fieldwise_init
struct PolicyCapture(Movable):
    var calls: SharedSlot[Int]
    var modulus: Int


def captured_equal(capture: PolicyCapture, left: Int, right: Int) -> Bool:
    capture.calls._unsafe_mut_pointer()[] += 1
    return left % capture.modulus == right % capture.modulus


def captured_keep(capture: PolicyCapture, error: Int) -> Bool:
    capture.calls._unsafe_mut_pointer()[] += 1
    return error >= capture.modulus


def captured_capacity(capture: PolicyCapture) -> Int:
    capture.calls._unsafe_mut_pointer()[] += 1
    return capture.modulus


def outcome_ttl(
    capture: PolicyCapture, outcome: Outcome[Int, FailureReason[Int]]
) -> Outcome[Optional[Duration], Defect]:
    capture.calls._unsafe_mut_pointer()[] += 1
    if outcome.is_success():
        return Outcome[Optional[Duration], Defect].success(
            Duration.from_milliseconds(5)
        )
    return Outcome[Optional[Duration], Defect].failure(
        Defect.library(LibraryDefect.MissingInterpreterOutcome)
    )


def policy_contract() raises:
    var controls = PreparedMemory(4, 512)
    var counters = PreparedMemory(1, 128)
    var calls = counters.reserve[Int]().initialize(0).share()
    var refused = False
    try:
        _ = CacheCapacity.bounded(0)
    except error:
        refused = error.code == MemoryError.InvalidRange
    assert_true(refused)
    refused = False
    try:
        _ = CacheAdmission[Int].captured[PolicyCapture, captured_capacity](
            0, PolicyCapture(calls.try_clone(), 83), controls
        )
    except error:
        refused = error.code == MemoryError.InvalidRange
    assert_true(refused)
    assert_equal(controls.usage().active, 0)
    var policy = CachePolicy[Int, Int].functions(
        CacheCapacity.bounded(2), equal, keep
    )
    assert_true(policy.equal(3, 3))
    assert_true(not policy.equal(3, 4))
    assert_true(policy.cache_failure(7))
    assert_true(not policy.cache_failure(-7))
    var config = CacheConfig[Int, Int](policy^, Duration.from_milliseconds(99))
    var copied = config.try_clone()
    assert_equal(copied.capacity().maximum().or_else(0), UInt(2))
    assert_true(copied.equal(5, 5))
    assert_equal(Bool(CacheCapacity.unbounded().maximum()), False)
    assert_equal(CacheCapacity.no_retention().maximum().or_else(99), UInt(0))
    var captured = CachePolicy[Int, Int].captured[
        PolicyCapture, captured_equal, captured_keep
    ](
        CacheCapacity.no_retention(),
        PolicyCapture(calls.try_clone(), 10),
        controls,
    )
    var alias = captured.try_clone()
    _ = captured^
    assert_true(alias.equal(13, 23))
    assert_true(alias.cache_failure(11))
    assert_equal(calls.value(), 2)
    _ = alias^
    assert_equal(controls.usage().active, 0)

    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(),
        CacheAdmission[Int].bounded(2, capacity_error),
    )
    assert_equal(options.admission.maximum().or_else(0), UInt(2))
    assert_equal(options.admission.capacity_error(), 71)
    var result = Outcome[Int, FailureReason[Int]].success(42)
    var fixed = options.ttl.select(result)
    var no_expiry = False
    try:
        no_expiry = not fixed^.take()
    except error:
        pass
    assert_true(no_expiry)
    var selected_ttl = CacheTtl[Int, Int].captured[PolicyCapture, outcome_ttl](
        PolicyCapture(calls.try_clone(), 10), controls
    )
    var ttl_alias = selected_ttl.try_clone()
    _ = selected_ttl^
    var selected = ttl_alias.select(result)
    var millis = UInt64(0)
    try:
        var ttl = selected^.take()
        millis = (
            UInt64(ttl.or_else(Duration()).subsec_nanoseconds()) // 1_000_000
        )
    except defect:
        pass
    assert_equal(millis, UInt64(5))
    var failure = Outcome[Int, FailureReason[Int]].failure(
        FailureReason[Int].expected(9)
    )
    var defective = ttl_alias.select(failure)
    assert_true(not defective.is_success())
    assert_true(not failure.is_success())
    _ = ttl_alias^
    assert_equal(controls.usage().active, 0)
    var captured_admission = CacheAdmission[Int].captured[
        PolicyCapture, captured_capacity
    ](1, PolicyCapture(calls.try_clone(), 83), controls)
    var admission_alias = captured_admission.try_clone()
    _ = captured_admission^
    assert_equal(admission_alias.capacity_error(), 83)
    _ = admission_alias^
    assert_equal(controls.usage().active, 0)
    var value = 0
    try:
        value = result^.take()
    except reason:
        pass
    assert_equal(value, 42)


def main() raises:
    raw_effect_contract()
    policy_contract()
    integrated_lookup()
    integrated_sharing()
    integrated_expiry()
    integrated_prepared()
    integrated_lifecycle()
    integrated_move_only()
    closed_scope_construction()
    registration_rejection()
    typed_constructor_contract()
    scope_abandonment_contract()
    typed_error_contract()
    regional_contract()
    independent_contract()
    context_contract()
    maintenance_contract()
    print(
        "Cache policies, native lookup, lifecycle and prepared ownership: PASS"
    )


struct RejectionFacts(Movable):
    var allowed: Atomic[Int64]
    var started: Atomic[Int64]
    var finished: Atomic[Int64]

    def __init__(out self):
        self.allowed = Atomic[Int64](0)
        self.started = Atomic[Int64](0)
        self.finished = Atomic[Int64](0)


@fieldwise_init
struct RejectedResource(Movable):
    var facts: SharedSlot[RejectionFacts]
    var cleanup: SharedValue[Int]

    def into_cleanup(deinit self) -> SharedValue[Int]:
        _ = self.facts^
        return self.cleanup^


@fieldwise_init
struct RejectedRelease(PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[SharedValue[Int]]
    var resource: Optional[RejectedResource]
    var started: Bool

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        ref facts = self.resource.value().facts
        if not self.started:
            self.started = True
            _ = facts._unsafe_mut_pointer()[].started.fetch_add(1)
            return None
        if facts.value().allowed.load() == 0:
            return None
        _ = facts._unsafe_mut_pointer()[].finished.fetch_add(1)
        var resource = self.resource.take()
        return Outcome[NoneType, Self.E].failure(
            Self.E.expected(resource^.into_cleanup())
        )


def release_rejected(
    var resource: RejectedResource, primary: PrimaryOutcome[SharedValue[Int]]
) -> RejectedRelease:
    return RejectedRelease(resource^, False)


def registration_rejection() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var cache = new_cache(
        environment,
        CacheCapacity.bounded(1),
        CacheTtl[Int, Int].fixed(),
        CacheAdmission[Int].unbounded(),
    )
    var shared = SharedScope[SharedValue[Int]].from_owner(
        environment.owner, environment.frames
    )
    var facts = (
        environment.frames.reserve[RejectionFacts]()
        .initialize(RejectionFacts())
        .share()
    )
    var acquired_facts = facts.try_clone()
    var cleanup = SharedValue[Int].prepare(environment.frames, 83)
    var pending = Optional(RejectedResource(acquired_facts^, cleanup^))

    def acquire() raises FailureReason[
        SharedValue[Int]
    ] {var shared^, mut pending} -> RejectedResource:
        shared.begin_close(PrimaryOutcome[SharedValue[Int]].succeeded())
        return pending.take()

    var context = RunContext()
    var loss = context._cleanup_context()
    # Admit the join before acquisition can install a rejected release.
    var selected = Pointer[ScopeOwner[SharedValue[Int]], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=environment.owner))
    )
    var rejections = _RejectionJoin[SharedValue[Int]].prepare(
        environment.frames, selected, loss^
    )
    try:
        _ = environment.owner.acquire_pending[
            RejectedResource,
            type_of(acquire),
            RejectedRelease,
            release_rejected,
        ](environment.frames, acquire)
    except reason:
        raise Error(
            "expected actual accepted acquisition before rejected commit"
        )
    assert_equal(facts.value().started.load(), 0)
    # Pair the real local scope with the same retained environment used by
    # construction. No metadata state or rejection record is fabricated.
    var installing = _Made[Int, Int, Int](
        Optional(
            Outcome[
                Cache[Int, Int, Int], FailureReason[SharedValue[Int]]
            ].success(cache^)
        ),
        unsafe_scope=selected,
        unsafe_rejections=rejections^,
    )
    while facts.value().started.load() == 0:
        assert_true(not installing.poll(context))
    assert_equal(facts.value().finished.load(), 0)
    assert_true(not installing.poll(context))
    facts._unsafe_mut_pointer()[].allowed.store(1)
    var terminal: Optional[
        Outcome[Cache[Int, Int, Int], FailureReason[SharedValue[Int]]]
    ] = None
    while not terminal:
        terminal = installing.poll(context)
    var report = terminal_report(terminal.take())
    assert_equal(facts.value().finished.load(), 1)
    var primary_closed = report.primary.visit(
        lambda () -> Bool: False,
        lambda (value: SharedValue[Int]) -> Bool: False,
        lambda (defect: Defect) -> Bool: defect.kind()
        == DefectKind.Library(LibraryDefect.ScopeRegistrationClosed),
        lambda () -> Bool: False,
        lambda (value: Refusal) -> Bool: False,
        lambda (value: ProviderFailure) -> Bool: False,
    )
    assert_true(primary_closed)
    assert_equal(report.cleanups.count(), 1)
    var child = report.cleanups.pop()
    assert_equal(
        child.value().visit(
            lambda (value: SharedValue[Int]) -> Int: value.with_value(number),
            lambda (value: Defect) -> Int: -1,
            lambda () -> Int: -2,
            lambda (value: Refusal) -> Int: -3,
            lambda (value: ProviderFailure) -> Int: -4,
        ),
        83,
    )
    assert_equal(environment.stats.value().factories.load(), 0)
    _ = report^
    _ = close_scope(environment)
