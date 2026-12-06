"""Actual predicate commits and owned maintenance retirement settlement."""
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, _GraphState
from effect.core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    LibraryDefect,
    Finalization,
)
from effect.memory.storage import MemoryPlan, MemoryError, SharedSlot
from effect.runtime.poll import PendingOperation, RunContext
from effect.cache.runtime import Cache
from effect.cache.entry import EntryKey
from effect.cache.shared import SharedValue
from effect.cache.config import CacheConfig, CacheOptions
from effect.cache.policy import (
    CacheCapacity,
    CachePolicy,
    CacheTtl,
    CacheAdmission,
)
from effect.cache.lifecycle import InvalidationCallbacks
from effect.scope.finalization import ensuring
from support import (
    Environment,
    Services,
    Business,
    make_environment,
    retain_services,
    make_business,
    load,
    run,
    success,
    close_scope,
    memory_code,
)


def equal(left: Int, right: Int) -> Bool:
    return left == right


def keep(error: Int) -> Bool:
    return True


def number(value: Int) -> Int:
    return value


struct CleanupControl(Movable):
    var ready: Atomic[Int64]
    var entered: Atomic[Int64]
    var finished: Atomic[Int64]
    var interrupted: Atomic[Int64]

    def __init__(out self):
        self.ready = Atomic[Int64](0)
        self.entered = Atomic[Int64](0)
        self.finished = Atomic[Int64](0)
        self.interrupted = Atomic[Int64](0)


@fieldwise_init
struct Cleanup(PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[Int]
    var control: SharedSlot[CleanupControl]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        self.control._unsafe_mut_pointer()[].entered.store(1)
        if context.interrupted():
            self.control._unsafe_mut_pointer()[].interrupted.store(1)
        if self.control.value().ready.load() == 0:
            return None
        _ = self.control._unsafe_mut_pointer()[].finished.fetch_add(1)
        return Outcome[NoneType, Self.E].failure(Self.E.expected(83))

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def cleanup_factory(
    control: SharedSlot[CleanupControl],
    mut environment: Business,
    context: RunContext,
) raises MemoryError -> Cleanup:
    return Cleanup(control.try_clone())


def new_cache(
    mut environment: Environment,
    var cleanup_control: Optional[SharedSlot[CleanupControl]] = None,
) raises -> Cache[Int, Int, Int]:
    var construction = environment.recipes.try_clone()
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()
    var config = CacheConfig[Int, Int](
        CachePolicy[Int, Int].functions(CacheCapacity.bounded(3), equal, keep),
        None,
    )
    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(), CacheAdmission[Int].unbounded()
    )

    def loader(
        var key: EntryKey[Int],
    ) {var recipes^, var stats^, var cleanup_control^} -> Effect[
        Int, Int, Business
    ]:
        var body = load(key, recipes, stats)
        if cleanup_control:
            try:
                var selected = recipes.try_clone()
                var cleanup = Effect[
                    NoneType, Int, Business
                ].pending_reason_unclassified[
                    SharedSlot[CleanupControl], Cleanup, cleanup_factory
                ](
                    cleanup_control.value().try_clone(), selected
                )
                return ensuring[Int, Int, Business, memory_code](
                    body^, cleanup^, selected
                )
            except error:
                return Effect[Int, Int, Business].refused(error^)
        return body^

    var installing = Cache[Int, Int, Int].make_with_shared_key[
        Services,
        Business,
        Environment,
        type_of(loader),
        retain_services,
        make_business,
    ](config^, options^, loader^, construction)
    return success(run(installing, environment))


struct MatchCounts(Movable):
    var chosen: Atomic[Int64]
    var committed: Atomic[Int64]
    var wrong_state: Atomic[Int64]

    def __init__(out self):
        self.chosen = Atomic[Int64](0)
        self.committed = Atomic[Int64](0)
        self.wrong_state = Atomic[Int64](0)


@fieldwise_init
struct MatchCapture(Movable, UnsafeAuditedCapture):
    var cache: Cache[Int, Int, Int]
    var counts: SharedSlot[MatchCounts]

    @staticmethod
    def audit_capture():
        require_owned_capture[Cache[Int, Int, Int]]()
        require_owned_capture[SharedSlot[MatchCounts]]()


def choose(
    capture: MatchCapture,
    key: Int,
    var value: Optional[SharedValue[Int]],
    pending: Bool,
) -> Bool:
    # This supported public read takes the cache gate, so the callback must run
    # outside lifecycle locks. Settled successful input is an owned alias.
    if capture.cache.is_closed() or pending or not value:
        capture.counts._unsafe_mut_pointer()[].wrong_state.store(1)
    if key == 1:
        _ = capture.counts._unsafe_mut_pointer()[].chosen.fetch_add(1)
        if value.value().with_value(number) != 10:
            capture.counts._unsafe_mut_pointer()[].wrong_state.store(1)
        return True
    return False


def committed(capture: MatchCapture):
    if capture.cache.is_closed():
        capture.counts._unsafe_mut_pointer()[].wrong_state.store(1)
    _ = capture.counts._unsafe_mut_pointer()[].committed.fetch_add(1)


def predicate_commit() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var cache = new_cache(environment)
    _ = success(run(cache.get[Environment](1, construction), environment))
    var other = success(
        run(cache.get[Environment](2, construction), environment)
    )
    var counts = (
        environment.frames.reserve[MatchCounts]()
        .initialize(MatchCounts())
        .share()
    )
    var owner = (
        environment.frames.reserve[MatchCapture]()
        .initialize(MatchCapture(cache.try_clone(), counts.try_clone()))
        .share()
    )
    var callbacks = InvalidationCallbacks[Int, Int, Int].from_shared[
        MatchCapture, choose, committed
    ](owner^)
    var recipe = cache.invalidate_matching_committed[Environment](
        callbacks^, construction
    )
    assert_equal(counts.value().committed.load(), Int64(0))
    _ = success(run(recipe, environment))
    assert_equal(counts.value().committed.load(), Int64(1))
    assert_true(counts.value().chosen.load() >= 1)
    assert_equal(counts.value().wrong_state.load(), Int64(0))
    _ = success(run(cache.get[Environment](1, construction), environment))
    var retained = success(
        run(cache.get[Environment](2, construction), environment)
    )
    assert_true(other.same_value(retained))
    assert_equal(environment.stats.value().factories.load(), Int64(3))
    var report = close_scope(environment)
    assert_true(not report.has_failures())


def cleanup_value(value: SharedValue[Int]) -> Int:
    return value.with_value(number)


def defect_value(value: Defect) -> Int:
    return -value.code


def refusal_value(value: Refusal) -> Int:
    return -value.code


def provider_value(value: ProviderFailure) -> Int:
    return -value.code


def interrupted_value() -> Int:
    return -1


def finalization(
    var reason: FailureReason[SharedValue[Int]],
) raises -> Finalization[SharedValue[Int]]:
    try:
        return reason^.take_finalization()
    except preserved:
        raise Error("expected retained cleanup report")


def owned_loss(replace: Bool) raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var control = (
        environment.frames.reserve[CleanupControl]()
        .initialize(CleanupControl())
        .share()
    )
    var cache = new_cache(environment, control.try_clone())
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var observing = cache.get[Environment](1, construction)
    var observer = _GraphState[
        SharedValue[Int], SharedValue[Int], Environment
    ]()
    var observer_context = RunContext()
    while environment.stats.value().loads.load() == 0:
        var pending = observer._unsafe_poll(
            observing, environment, observer_context
        )
        assert_true(not pending)
    var maintenance: Effect[NoneType, SharedValue[Int], Environment]
    if replace:
        maintenance = cache.set[Environment](1, 200, construction)
    else:
        maintenance = cache.clear[Environment](construction)
    var state = _GraphState[NoneType, SharedValue[Int], Environment]()
    var context = RunContext()
    while control.value().entered.load() == 0:
        var pending = state._unsafe_poll(maintenance, environment, context)
        assert_true(not pending)
    control._unsafe_mut_pointer()[].ready.store(1)
    # Supported external driver settlement joins the actual accepted loader and
    # its protected cleanup before the graph owner can be released.
    var loss = state._unsafe_settle_driver_loss(maintenance, environment)
    assert_true(Bool(loss))
    var reason = loss.take()
    var details = finalization(reason^)
    assert_true(details.primary.is_success())
    assert_equal(details.cleanups.count(), 1)
    var child = details.cleanups.pop()
    assert_equal(
        child.take().visit(
            cleanup_value,
            defect_value,
            interrupted_value,
            refusal_value,
            provider_value,
        ),
        83,
    )
    assert_equal(control.value().finished.load(), Int64(1))
    assert_equal(control.value().interrupted.load(), Int64(0))
    assert_true(not cache.is_closed())
    var observed: Optional[
        Outcome[SharedValue[Int], FailureReason[SharedValue[Int]]]
    ] = None
    while not observed:
        observed = observer._unsafe_poll(
            observing, environment, observer_context
        )
    var old = observed.take()
    var old_report: Optional[Finalization[SharedValue[Int]]] = None
    try:
        _ = old^.take()
    except old_reason:
        old_report = finalization(old_reason^)
    assert_true(Bool(old_report))
    assert_true(old_report.value().primary.is_interrupted())
    assert_equal(old_report.value().cleanups.count(), 1)
    var current = success(
        run(cache.try_get[Environment](1, construction), environment)
    )
    if replace:
        assert_equal(current.value().with_value(number), 200)
    else:
        assert_true(not current)
    var report = close_scope(environment)
    assert_true(not report.has_failures())


def main() raises:
    predicate_commit()
    owned_loss(False)
    owned_loss(True)
    shutdown_driver_guard_roles()
    prepared_invalidation_retains_and_joins()
    print("Cache predicate commit and owned maintenance retirement: PASS")


from effect.cache.lifecycle import ShutdownOperation, CacheShutdownFinalizer


def _library_reason(var reason: FailureReason[SharedValue[Int]]) raises -> Int:
    var defect: Defect
    try:
        defect = reason^.take_defect()
    except other:
        raise Error("expected cache driver defect")
    var kind = defect.kind()
    if not kind.reason:
        raise Error("expected canonical library reason")
    return kind.reason.value().code()


def shutdown_driver_guard_roles() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var control = (
        environment.frames.reserve[CleanupControl]()
        .initialize(CleanupControl())
        .share()
    )
    var cache = new_cache(environment, control.try_clone())
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var observing = cache.get[Environment](1, construction)
    var observer = _GraphState[
        SharedValue[Int], SharedValue[Int], Environment
    ]()
    var observer_context = RunContext()
    while environment.stats.value().loads.load() == 0:
        assert_true(
            not observer._unsafe_poll(observing, environment, observer_context)
        )
    var operation = ShutdownOperation[Int, Int, Int](cache.try_clone())
    assert_equal(
        _library_reason(operation.driver_lost()),
        LibraryDefect.RunDriverDropped.code(),
    )
    var context = RunContext()
    while control.value().entered.load() == 0:
        assert_true(not operation.poll(context))
    assert_true(Bool(operation.shutdown_driver))
    assert_equal(
        _library_reason(operation.driver_lost()),
        LibraryDefect.CacheShutdownDriverDropped.code(),
    )
    control._unsafe_mut_pointer()[].ready.store(1)
    while True:
        if case .some(var settled) = operation.poll(context):
            var status = success(settled^)
            assert_true(not status.is_clean())
            break
    assert_equal(
        _library_reason(operation.driver_lost()),
        LibraryDefect.RunDriverDropped.code(),
    )
    var finalizer = CacheShutdownFinalizer[Int, Int, Int](operation^)
    assert_equal(
        _library_reason(finalizer.driver_lost()),
        LibraryDefect.RunDriverDropped.code(),
    )
    while True:
        if case .some(var result) = observer._unsafe_poll(
            observing, environment, observer_context
        ):
            try:
                _ = result^.take()
            except reason:
                var details = finalization(reason^)
                assert_true(details.primary.is_interrupted())
                assert_equal(details.cleanups.count(), 1)
            break
    var report = close_scope(environment)
    assert_true(report.has_failures())
    assert_equal(control.value().finished.load(), Int64(1))


from effect.cache.runtime import Entry, Diagnostic
from effect.cache.prepared import (
    CacheKey,
    PreparedCacheCapacity,
    PreparedCacheStorage,
)
from effect.cache.errors import PreparedCacheRefusals
from effect.cache.construction import (
    make_prepared_with_refusals,
    prepared_loader_demand_for,
)
from support import RefusalCapture, memory_refusal, active_refusal, load_number


def prepared_invalidation_retains_and_joins() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var construction = environment.recipes.try_clone()
    var recipes = environment.recipes.try_clone()
    var stats = environment.stats.try_clone()
    var control = (
        environment.frames.reserve[CleanupControl]()
        .initialize(CleanupControl())
        .share()
    )
    var cleanup_control = control.try_clone()

    def loader(
        var key: CacheKey[Int],
    ) {var recipes^, var stats^, var cleanup_control^} -> Effect[
        Int, Int, Business
    ]:
        var body = load_number(key.value(), recipes, stats)
        if key.value() == 2:
            try:
                var selected = recipes.try_clone()
                var cleanup = Effect[
                    NoneType, Int, Business
                ].pending_reason_unclassified[
                    SharedSlot[CleanupControl], Cleanup, cleanup_factory
                ](
                    cleanup_control.try_clone(), selected
                )
                return ensuring[Int, Int, Business, memory_code](
                    body^, cleanup^, selected
                )
            except error:
                return Effect[Int, Int, Business].refused(error^)
        return body^

    var demand = prepared_loader_demand_for[
        Int, Int, Int, Services, Business, type_of(loader), make_business
    ]()
    var capacity = PreparedCacheCapacity(
        CacheCapacity.bounded(2), 2, 4, 4, 4, 4, 4, 2, 4, 8, 4, 0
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
        CachePolicy[Int, Int].functions(CacheCapacity.bounded(2), equal, keep),
        None,
    )

    def capacity_error() -> Int:
        return 71

    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(),
        CacheAdmission[Int].bounded(2, capacity_error),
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
    var cache = success(run(installing, environment))
    var first: CacheKey[Int]
    var pending_key: CacheKey[Int]
    try:
        first = cache.prepare_key(1)
        pending_key = cache.prepare_key(2)
    except preserved:
        raise Error("expected admitted prepared maintenance keys")
    var retained = success(
        run(
            cache.get_prepared[Environment](first.try_clone(), construction),
            environment,
        )
    )
    var invalidating = cache.invalidate_prepared[Environment](
        first.try_clone(), construction
    )
    var unchanged = success(
        run(
            cache.try_get_prepared[Environment](
                first.try_clone(), construction
            ),
            environment,
        )
    )
    assert_true(retained.same_value(unchanged.value()))
    _ = success(run(invalidating, environment))
    assert_true(
        not success(
            run(
                cache.try_get_prepared[Environment](first^, construction),
                environment,
            )
        )
    )
    assert_equal(retained.with_value(number), 10)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var observing = cache.get_prepared[Environment](
        pending_key.try_clone(), construction
    )
    var observer = _GraphState[
        SharedValue[Int], SharedValue[Int], Environment
    ]()
    var observer_context = RunContext()
    while environment.stats.value().loads.load() < 2:
        assert_true(
            not observer._unsafe_poll(observing, environment, observer_context)
        )
    var maintenance = cache.invalidate_prepared[Environment](
        pending_key^, construction
    )
    var state = _GraphState[NoneType, SharedValue[Int], Environment]()
    var context = RunContext()
    while control.value().entered.load() == 0:
        assert_true(not state._unsafe_poll(maintenance, environment, context))
    control._unsafe_mut_pointer()[].ready.store(1)
    while True:
        if case .some(var outcome) = state._unsafe_poll(
            maintenance, environment, context
        ):
            try:
                _ = outcome^.take()
            except reason:
                var details = finalization(reason^)
                assert_true(details.primary.is_success())
                assert_equal(details.cleanups.count(), 1)
            break
    assert_equal(control.value().finished.load(), Int64(1))
    while True:
        if case .some(var outcome) = observer._unsafe_poll(
            observing, environment, observer_context
        ):
            try:
                _ = outcome^.take()
            except reason:
                var details = finalization(reason^)
                assert_true(details.primary.is_interrupted())
            break
    var report = close_scope(environment)
    assert_true(not report.has_failures())
