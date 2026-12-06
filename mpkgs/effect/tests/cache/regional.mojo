"""One Cache shares results from each invocation's selected regional authority."""
from std.testing import assert_equal, assert_true
from effect.core.capture import UnsafeAuditedCapture
from effect.core.computation import Effect, _GraphState
from effect.core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from effect.memory.storage import (
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    MemoryError,
    SharedSlot,
)
from effect.cache.runtime import Cache
from effect.cache.shared import SharedValue
from effect.cache.config import CacheConfig, CacheOptions
from effect.cache.policy import (
    CachePolicy,
    CacheCapacity,
    CacheTtl,
    CacheAdmission,
)
from effect.runtime.poll import PendingOperation, RunContext
from support import (
    Environment,
    Services,
    Business,
    Stats,
    make_environment,
    retain_services,
    make_business,
    run,
    success,
    close_scope,
)


struct WorkOne:
    pass


struct CleanupOne:
    pass


struct WorkTwo:
    pass


struct CleanupTwo:
    pass


@fieldwise_init
struct ConsumerInput(Movable, UnsafeAuditedCapture):
    var key: Int
    var work: PreparedMemory
    var cleanup: PreparedMemory
    var stats: SharedSlot[Stats]

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct RegionalConsumer(PendingOperation, UnsafeAuditedCapture):
    comptime A = Int
    comptime E = FailureReason[Int]
    var input: ConsumerInput
    var done: Bool

    @staticmethod
    def audit_capture():
        ConsumerInput.audit_capture()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        if self.done:
            return None
        self.done = True
        _ = self.input.stats._unsafe_mut_pointer()[].loads.fetch_add(1)
        try:
            var work = context.work_memory(self.input.work)
            var cleanup = context.cleanup_memory(self.input.cleanup)
            if not work.same_backing(
                self.input.work
            ) or not cleanup.same_backing(self.input.cleanup):
                return Outcome[Int, Self.E].failure(Self.E.expected(-7101))
            # Actual business cells use the selected work and cleanup regions.
            var value = work.reserve[Int]().initialize(self.input.key * 10)
            var release_value = cleanup.reserve[Int]().initialize(
                self.input.key
            )
            return Outcome[Int, Self.E].success(
                value.value() + release_value.value() - self.input.key
            )
        except error:
            return Outcome[Int, Self.E].failure(
                Self.E.defected(Defect.from_memory(error))
            )

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def consumer(
    input: ConsumerInput, mut environment: Business, context: RunContext
) raises MemoryError -> RegionalConsumer:
    return RegionalConsumer(
        ConsumerInput(
            input.key,
            input.work.try_clone(),
            input.cleanup.try_clone(),
            input.stats.try_clone(),
        ),
        False,
    )


@fieldwise_init
struct RegionalLoader(
    Movable, UnsafeAuditedCapture, def(Int) -> Effect[Int, Int, Business]
):
    var recipes: PreparedMemory
    var first_work: PreparedMemory
    var first_cleanup: PreparedMemory
    var second_work: PreparedMemory
    var second_cleanup: PreparedMemory
    var stats: SharedSlot[Stats]

    @staticmethod
    def audit_capture():
        pass

    def __call__(self, key: Int) -> Effect[Int, Int, Business]:
        _ = self.stats._unsafe_mut_pointer()[].factories.fetch_add(1)
        try:
            var input: ConsumerInput
            if key == 1:
                input = ConsumerInput(
                    key,
                    self.first_work.try_clone(),
                    self.first_cleanup.try_clone(),
                    self.stats.try_clone(),
                )
            else:
                input = ConsumerInput(
                    key,
                    self.second_work.try_clone(),
                    self.second_cleanup.try_clone(),
                    self.stats.try_clone(),
                )
            var recipes = self.recipes.try_clone()
            return Effect[Int, Int, Business].pending_reason_unclassified[
                ConsumerInput, RegionalConsumer, consumer
            ](input^, recipes)
        except error:
            return Effect[Int, Int, Business].refused(error^)


def selected[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    recipe: Effect[A, E, Environment],
    mut environment: Environment,
    mut context: RunContext,
) -> Outcome[A, FailureReason[E]]:
    var state = _GraphState[A, E, Environment]()
    while True:
        if case .some(var result) = state._unsafe_poll(
            recipe, environment, context
        ):
            return result^


def equal(left: Int, right: Int) -> Bool:
    return left == right


def keep(error: Int) -> Bool:
    return True


def number(value: Int) -> Int:
    return value


def main() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var environment = make_environment(plan)
    var first_work_region = plan.partition(Partition[WorkOne](128, 16384))
    var first_cleanup_region = plan.partition(Partition[CleanupOne](64, 16384))
    var second_work_region = plan.partition(Partition[WorkTwo](128, 16384))
    var second_cleanup_region = plan.partition(Partition[CleanupTwo](64, 16384))
    var first_work = first_work_region.select(RegionKey[WorkOne]()).try_clone()
    var first_cleanup = first_cleanup_region.select(
        RegionKey[CleanupOne]()
    ).try_clone()
    var second_work = second_work_region.select(
        RegionKey[WorkTwo]()
    ).try_clone()
    var second_cleanup = second_cleanup_region.select(
        RegionKey[CleanupTwo]()
    ).try_clone()
    var construction = environment.recipes.try_clone()
    var loader = RegionalLoader(
        environment.recipes.try_clone(),
        first_work.try_clone(),
        first_cleanup.try_clone(),
        second_work.try_clone(),
        second_cleanup.try_clone(),
        environment.stats.try_clone(),
    )
    var config = CacheConfig[Int, Int](
        CachePolicy[Int, Int].functions(CacheCapacity.bounded(2), equal, keep),
        None,
    )
    var options = CacheOptions[Int, Int](
        CacheTtl[Int, Int].fixed(), CacheAdmission[Int].unbounded()
    )
    var installing = Cache[Int, Int, Int].make_with_options[
        Services,
        Business,
        Environment,
        RegionalLoader,
        retain_services,
        make_business,
    ](config^, options^, loader^, construction)
    var cache = success(run(installing, environment))
    var first_context = RunContext()
    first_context._work_frames = first_work.try_clone()
    first_context._cleanup_frames = first_cleanup.try_clone()
    var first_recipe = cache.get[Environment](1, construction)
    var first = success(selected(first_recipe, environment, first_context))
    assert_equal(first.with_value(number), 10)
    assert_true(first._owner._unsafe_header == first_work._unsafe_header)
    assert_true(first_cleanup.usage().attempts > 0)
    var second_context = RunContext()
    second_context._work_frames = second_work.try_clone()
    second_context._cleanup_frames = second_cleanup.try_clone()
    var hit_recipe = cache.get[Environment](1, construction)
    var hit = success(selected(hit_recipe, environment, second_context))
    assert_true(first.same_value(hit))
    assert_equal(environment.stats.value().factories.load(), 1)
    var second_recipe = cache.get[Environment](2, construction)
    var second = success(selected(second_recipe, environment, second_context))
    assert_equal(second.with_value(number), 20)
    assert_true(second._owner._unsafe_header == second_work._unsafe_header)
    assert_true(second_cleanup.usage().attempts > 0)
    assert_equal(environment.stats.value().factories.load(), 2)
    assert_equal(environment.stats.value().loads.load(), 2)
    var report = close_scope(environment)
    assert_true(not report.has_failures())
    _ = first_recipe^
    _ = hit_recipe^
    _ = second_recipe^
    _ = cache^
    _ = installing^
    assert_equal(first_work.usage().active, 1)
    assert_equal(second_work.usage().active, 1)
    assert_equal(first_cleanup.usage().active, 0)
    assert_equal(second_cleanup.usage().active, 0)
    _ = first^
    _ = hit^
    _ = second^
    assert_equal(first_work.usage().active, 0)
    assert_equal(second_work.usage().active, 0)
    print(
        "Cache regional outcomes: selected work/cleanup roots, retained"
        " identity, independent invocation backing and complete retirement"
        " passed"
    )
