"""Ordinary scope loss drains accepted cache work through owned library APIs."""
from std.testing import assert_equal, assert_true
from std.utils.lock import BlockingScopedLock
from std.runtime._asyncrt import create_raising_task
from std.builtin._coroutine import _suspend_async
from effect.cache.runtime import Cache, CacheShutdown
from effect.cache.entry import EntryKey
from effect.cache.shared import SharedValue
from effect.cache.policy import (
    CacheCapacity,
    CachePolicy,
    CacheTtl,
    CacheAdmission,
)
from effect.cache.config import CacheConfig, CacheOptions
from effect.core.computation import Effect, _GraphState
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
from effect.runtime.wake import _schedule_resume
from effect.scope.owner import ScopeOwner
from support import (
    Services,
    Business,
    Environment,
    retain_services,
    make_business,
    make_environment,
    load,
    run,
    success,
)


def _equal(left: Int, right: Int) -> Bool:
    return left == right


def _keep(error: Int) -> Bool:
    return False


def _interrupted(
    var result: Outcome[SharedValue[Int], FailureReason[SharedValue[Int]]]
) -> Bool:
    try:
        _ = result^.take()
    except reason:
        return reason.is_interrupted()
    return False


def _is_closed(defect: Defect) -> Bool:
    var kind = defect.kind()
    return (
        kind.reason
        and kind.reason.value().code() == LibraryDefect.CacheClosed.code()
    )


def _assert_abandoned(cache: Cache[Int, Int, Int]) raises:
    var inner = cache._unsafe_inner._unsafe_mut_pointer()
    with BlockingScopedLock(inner[].gate):
        assert_true(inner[].state.closed)
        # Scope abandonment has not claimed or forged canonical shutdown.
        assert_equal(inner[].state.shutdown.code, CacheShutdown[Int].Open)
        assert_true(Bool(inner[].state.owner_loss))
        var kind = inner[].state.owner_loss.value().kind()
        assert_true(Bool(kind.reason))
        assert_equal(
            kind.reason.value().code(), LibraryDefect.ScopeOwnerDropped.code()
        )
        for index in range(len(inner[].state.active)):
            var entry = inner[].state.active.get(index)._unsafe_mut_pointer()
            with BlockingScopedLock(entry[].gate):
                assert_true(entry[].state.invalidated)
        for index in range(len(inner[].state.retained)):
            var entry = inner[].state.retained.get(index)._unsafe_mut_pointer()
            with BlockingScopedLock(entry[].gate):
                assert_true(entry[].state.invalidated)
    assert_true(inner[].parent._root.is_requested())


def _new_cache(mut environment: Environment) raises -> Cache[Int, Int, Int]:
    var controls = environment.recipes.try_clone()
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()

    def loader(
        var key: EntryKey[Int],
    ) {var recipes^, var stats^} -> Effect[Int, Int, Business]:
        return load(key, recipes, stats)

    var config = CacheConfig[Int, Int](
        CachePolicy[Int, Int].functions(
            CacheCapacity.no_retention(), _equal, _keep
        ),
        None,
    )
    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(), CacheAdmission[Int].unbounded()
    )
    var installing = Cache[Int, Int, Int].make_with_shared_key[
        Services,
        Business,
        Environment,
        type_of(loader),
        retain_services,
        make_business,
    ](config^, options^, loader^, controls)
    return success(run(installing, environment))


def ordinary_scope_abandonment() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var controls = environment.recipes.try_clone()
    var cache = _new_cache(environment)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var loading = cache.get[Environment](23, controls)
    var cursor = _GraphState[SharedValue[Int], SharedValue[Int], Environment]()
    var context = RunContext()
    while environment.stats.value().loads.load() == 0:
        var pending = cursor._unsafe_poll(loading, environment, context)
        assert_true(not pending)
    # Settle this observer through its supported cancellation path before
    # abandoning the scope. The accepted producer remains owned by the cache.
    context.cancellation_requested = True
    var cancelled: Optional[
        Outcome[SharedValue[Int], FailureReason[SharedValue[Int]]]
    ] = None
    while not cancelled:
        cancelled = cursor._unsafe_poll(loading, environment, context)
    assert_true(_interrupted(cancelled.take()))
    assert_equal(environment.stats.value().interrupts.load(), 0)
    assert_equal(environment.stats.value().factories.load(), 1)
    # Replacing the ordinary owner invokes its normal destructor. No suspended
    # native frame, coroutine handle, or internal receipt is destroyed here.
    environment.owner = ScopeOwner[SharedValue[Int]](suspending_releases=True)
    assert_true(cache.is_closed())
    _assert_abandoned(cache)
    assert_equal(environment.stats.value().factories.load(), 1)
    var ended = success(run(cache.shutdown[Environment](controls), environment))
    assert_true(not ended.is_clean())
    var rejected = run(loading, environment)
    var closed = rejected.visit(
        lambda (value: SharedValue[Int]) -> Bool: False,
        lambda (reason: FailureReason[SharedValue[Int]]) -> Bool: reason.visit(
            lambda (value: SharedValue[Int]) -> Bool: False,
            lambda (value: Refusal) -> Bool: False,
            lambda () -> Bool: False,
            lambda (value: ProviderFailure) -> Bool: False,
            _is_closed,
            lambda (value: Finalization[SharedValue[Int]]) -> Bool: False,
        ),
    )
    assert_true(closed)
    _ = cache


__async def _observe(
    recipe: Effect[SharedValue[Int], SharedValue[Int], Business],
    mut environment: Business,
) raises -> Outcome[SharedValue[Int], FailureReason[SharedValue[Int]]]:
    var cursor = _GraphState[SharedValue[Int], SharedValue[Int], Business]()
    var context = RunContext()
    while True:
        if case .some(var outcome) = cursor._unsafe_poll(
            recipe, environment, context
        ):
            return outcome^
        _suspend_async(_schedule_resume)


__async def _observe_and_abandon(
    recipe: Effect[SharedValue[Int], SharedValue[Int], Business],
    mut observing: Business,
    mut environment: Environment,
) raises -> Outcome[SharedValue[Int], FailureReason[SharedValue[Int]]]:
    var observer = create_raising_task(_observe(recipe, observing))
    # Yield the coordinating task while the observer admits producer work.
    # Its task owner stays live until the ordinary scope has drained that work.
    while environment.stats.value().loads.load() == 0:
        _ = environment.owner.is_closed()
        _suspend_async(_schedule_resume)
    environment.owner = ScopeOwner[SharedValue[Int]](suspending_releases=True)
    return observer^.wait()


def concurrent_scope_abandonment() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var controls = environment.recipes.try_clone()
    var cache = _new_cache(environment)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var recipe = cache.get[Business](29, controls)
    var observing = Business(
        environment.frames.try_clone(), environment.stats.try_clone()
    )
    var coordinating = create_raising_task(
        _observe_and_abandon(recipe, observing, environment)
    )
    var outcome = coordinating^.wait()
    assert_true(cache.is_closed())
    _assert_abandoned(cache)
    assert_true(_interrupted(outcome^))
    var ended = success(run(cache.shutdown[Environment](controls), environment))
    assert_true(not ended.is_clean())
    assert_equal(environment.stats.value().factories.load(), 1)
    _ = cache


def main() raises:
    ordinary_scope_abandonment()
    concurrent_scope_abandonment()
    independent_scope_abandonment()
    already_closed_scope_rejects_installation()
    print("Cache ordinary scope abandonment: PASS")


from independent import independent_cache


def independent_scope_abandonment() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var controls = environment.recipes.try_clone()
    var cache = independent_cache(plan, environment)
    assert_true(cache._unsafe_inner.value().independent)
    environment.owner = ScopeOwner[SharedValue[Int]](suspending_releases=True)
    _assert_abandoned(cache)
    var ended = success(run(cache.shutdown[Environment](controls), environment))
    assert_true(not ended.is_clean())


from support import close_scope


def already_closed_scope_rejects_installation() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var closed = close_scope(environment)
    assert_true(not closed.has_failures())
    var baseline = environment.service.usage().active
    var controls = environment.recipes.try_clone()
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()

    def loader(
        var key: EntryKey[Int],
    ) {var recipes^, var stats^} -> Effect[Int, Int, Business]:
        return load(key, recipes, stats)

    var config = CacheConfig[Int, Int](
        CachePolicy[Int, Int].functions(
            CacheCapacity.no_retention(), _equal, _keep
        ),
        None,
    )
    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(), CacheAdmission[Int].unbounded()
    )
    var installing = Cache[Int, Int, Int].make_with_shared_key[
        Services,
        Business,
        Environment,
        type_of(loader),
        retain_services,
        make_business,
    ](config^, options^, loader^, controls)
    assert_equal(environment.stats.value().factories.load(), 0)
    var result = run(installing, environment)
    var rejected = False
    try:
        _ = result^.take()
    except reason:
        assert_equal(reason.cleanup_count(), 0)
        var defect: Defect
        try:
            defect = reason^.take_defect()
        except other:
            raise Error("expected closed scope registration defect")
        var kind = defect.kind()
        assert_true(Bool(kind.reason))
        assert_equal(
            kind.reason.value().code(),
            LibraryDefect.ScopeRegistrationClosed.code(),
        )
        rejected = True
    assert_true(rejected)
    _ = installing^
    assert_equal(environment.stats.value().factories.load(), 0)
    assert_equal(environment.stats.value().loads.load(), 0)
    assert_equal(environment.service.usage().active, baseline)
