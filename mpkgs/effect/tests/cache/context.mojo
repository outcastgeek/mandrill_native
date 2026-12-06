"""Real loader context inheritance and unattended prepared-control reuse."""
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from std.time import monotonic, sleep
from effect.core.capture import UnsafeAuditedCapture
from effect.core.computation import Effect, _GraphState
from effect.core.outcome import Outcome, FailureReason, Interrupted
from effect.memory.storage import MemoryPlan, Partition, SharedSlot, MemoryError
from effect.memory.frames import RunFrames
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.trace import SpanId
from effect.cache.shared import SharedValue
from effect.cache.entry import EntryKey
from effect.cache.runtime import Cache, Entry, Diagnostic
from effect.cache.prepared import (
    CacheKey,
    PreparedCacheCapacity,
    PreparedCacheStorage,
)
from effect.cache.errors import PreparedCacheRefusals
from effect.cache.construction import (
    make_with_shared_key,
    make_prepared_with_refusals,
    prepared_loader_demand_for,
)
from effect.cache.config import CacheConfig, CacheOptions
from effect.cache.policy import (
    CachePolicy,
    CacheCapacity,
    CacheTtl,
    CacheAdmission,
)
from support import (
    Services,
    Business,
    Environment,
    RefusalCapture,
    memory_refusal,
    active_refusal,
    make_environment,
    retain_services,
    make_business,
    close_scope,
    load_number,
    run,
    success,
)


struct SelectedWork:
    pass


struct SelectedCleanup:
    pass


@fieldwise_init
struct ContextFacts(Movable, UnsafeAuditedCapture):
    var work: Int
    var cleanup: Int
    var roots: Int
    var children: Int
    var observed: Atomic[Int64]

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct ProbeCapture(Movable, UnsafeAuditedCapture):
    var facts: SharedSlot[ContextFacts]
    var number: Int

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct ProbeOperation(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var number: Int
    var done: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        if self.done:
            return None
        self.done = True
        return Outcome[Int, Self.E].success(self.number)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.interrupted()


def probe(
    capture: ProbeCapture, mut environment: Business, context: RunContext
) raises MemoryError -> ProbeOperation:
    var flags = Int64(0)
    if case .some(span) = context.trace.span_text():
        if String(span) == "cache-loader-context":
            flags |= 1
    if (
        context.work_memory(environment.memory()).identity()
        == capture.facts.value().work
    ):
        flags |= 2
    if (
        context.cleanup_memory(environment.memory()).identity()
        == capture.facts.value().cleanup
    ):
        flags |= 4
    if context._root_cancellations:
        if (
            context._root_cancellations.value()._children._unsafe_memory.identity()
            == capture.facts.value().roots
        ):
            flags |= 8
    if context._child_cancellations:
        if (
            context._child_cancellations.value()._children._unsafe_memory.identity()
            == capture.facts.value().children
        ):
            flags |= 16
    capture.facts._unsafe_mut_pointer()[].observed.store(flags)
    return ProbeOperation(capture.number, False)


def equal(left: Int, right: Int) -> Bool:
    return left == right


def keep(error: Int) -> Bool:
    return False


def capacity_error() -> Int:
    return 71


def number(value: Int) -> Int:
    return value


def loader_context() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
    var work = plan.partition(Partition[SelectedWork](64, 16384))
    var cleanup = plan.partition(Partition[SelectedCleanup](64, 16384))
    var selected = RunFrames(
        work._memory.try_clone(), cleanup._memory.try_clone()
    )
    selected = selected^.with_cancellation(plan, 16, 4)
    selected = selected^.with_child_cancellation_groups(plan, 32, 4, 8, 4)
    var context = RunContext()
    selected._configure_context(context)
    context.trace.span = SpanId("cache-loader-context", environment.frames)
    var facts = (
        environment.frames.reserve[ContextFacts]()
        .initialize(
            ContextFacts(
                selected.work().identity(),
                selected.cleanup().identity(),
                selected._cancellations.value()._children._unsafe_memory.identity(),
                selected._child_cancellations.value()._children._unsafe_memory.identity(),
                Atomic[Int64](0),
            )
        )
        .share()
    )
    var recipe_owner = environment.recipes.try_clone()
    var fact_owner = facts.try_clone()

    def loader(
        var key: EntryKey[Int],
    ) {var recipe_owner^, var fact_owner^} -> Effect[Int, Int, Business]:
        try:
            var memory = recipe_owner.try_clone()
            return Effect[Int, Int, Business].pending_reason_unclassified[
                ProbeCapture, ProbeOperation, probe
            ](ProbeCapture(fact_owner.try_clone(), key.value()), memory)
        except error:
            return Effect[Int, Int, Business].refused(error^)

    var construction = environment.recipes.try_clone()
    var config = CacheConfig[Int, Int](
        CachePolicy[Int, Int].functions(
            CacheCapacity.no_retention(), equal, keep
        ),
        None,
    )
    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(), CacheAdmission[Int].unbounded()
    )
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
    var cache = success(run(installing, environment))
    var getting = cache.get[Environment](42, construction)
    var state = _GraphState[SharedValue[Int], SharedValue[Int], Environment]()
    var completed: Optional[
        Outcome[SharedValue[Int], FailureReason[SharedValue[Int]]]
    ] = None
    while not completed:
        completed = state._unsafe_poll(getting, environment, context)
    var value = success(completed.take())
    assert_equal(value.with_value(number), 42)
    assert_equal(facts.value().observed.load(), Int64(31))
    _ = value^
    assert_true(not close_scope(environment).has_failures())


def unattended_reuse() raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var environment = make_environment(plan)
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
    var storage = PreparedCacheStorage[
        Int, Int, Int, Entry[Int, Int, Int], Diagnostic[Int, Int, Int]
    ].prepare(plan, capacity, demand)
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
    var cache = success(run(installing, environment))
    var key = cache.prepare_key(5)
    environment.stats._unsafe_mut_pointer()[].allow.store(0)
    var getting = cache.get_prepared[Environment](key.try_clone(), construction)
    var state = _GraphState[SharedValue[Int], SharedValue[Int], Environment]()
    var context = RunContext()
    while environment.stats.value().loads.load() == 0:
        var early = state._unsafe_poll(getting, environment, context)
        assert_true(not early)
    context.request_cancel()
    var withdrawn: Optional[
        Outcome[SharedValue[Int], FailureReason[SharedValue[Int]]]
    ] = None
    while not withdrawn:
        withdrawn = state._unsafe_poll(getting, environment, context)
    var interrupted = False
    try:
        _ = withdrawn.take().take()
    except reason:
        interrupted = reason._arm.isa[Interrupted]()
    assert_true(interrupted)
    assert_equal(environment.stats.value().interrupts.load(), 0)
    environment.stats._unsafe_mut_pointer()[].allow.store(1)
    # Metadata reads only: no lookup, maintenance, shutdown or foreground
    # retirement is allowed to help the orphan's producer-control release.
    var deadline = monotonic() + 5_000_000_000
    while view.payloads.loader.usage().active != 0 and monotonic() < deadline:
        sleep(0.00001)
    assert_equal(view.payloads.loader.usage().active, 0)
    assert_equal(environment.stats.value().factories.load(), 1)
    var again = cache.get_prepared[Environment](key.try_clone(), construction)
    var reused = run(again, environment)
    var value = success(reused^)
    assert_equal(value.with_value(number), 50)
    assert_equal(environment.stats.value().factories.load(), 2)
    _ = value^
    assert_true(not close_scope(environment).has_failures())


def main() raises:
    loader_context()
    unattended_reuse()
    print(
        "Cache loader trace/frame/bank inheritance and unattended prepared"
        " reuse: PASS"
    )
