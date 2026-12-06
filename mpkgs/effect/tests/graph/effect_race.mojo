"""Terminal Effect racing uses native child readiness, not MAX launch receipts."""
from std.atomic import Atomic
from std.collections import Array
from std.testing import assert_equal, assert_true
from max.gpu.host import DeviceContext
from effect.runtime.effect_race import race_effects_with_storage
from effect.runtime.max_cpu import HasMAXTaskProvider, MAXCPUProvider
from effect.runtime.shared_fork import HasTaskEnvironment
from effect.runtime.poll import PendingOperation, RunContext
from effect.core.computation import Effect, EffectConstruction, Exit
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    FailureReason,
    PrimaryOutcome,
    Finalization,
    CleanupRecord,
    CleanupCustody,
    CleanupFailure,
    ReadyCleanup,
    Refusal,
    ProviderFailure,
    Defect,
)
from effect.memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Reservation,
    MemoryPlan,
    Partition,
    RegionKey,
)
from effect.memory.frames import RunFrames
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits


@fieldwise_init
struct Value(Movable):
    var number: Int


@fieldwise_init
struct Problem(Movable):
    var code: Int


@fieldwise_init
struct Gate(Movable):
    var entered: Atomic[Int]
    var retired: Atomic[Int]
    var factories: Atomic[Int]


@fieldwise_init
struct Environment(HasMAXTaskProvider, HasMemory, HasTaskEnvironment):
    comptime task_width = 1
    var frames: PreparedMemory
    var tasks: MAXCPUProvider[1]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def task_provider(ref self) -> ref[self] MAXCPUProvider[1]:
        return self.tasks

    def task_environment(self) raises MemoryError -> Self:
        return Self(self.frames.try_clone(), self.tasks.try_clone())


def capacity(error: MemoryError) -> Problem:
    return Problem(error.code)


struct Work(PendingOperation):
    comptime A = Value
    comptime E = FailureReason[Problem]
    var gate: SharedSlot[Gate]
    var mode: Int
    var entered: Bool
    var done: Bool
    var cleanup: Optional[Reservation[CleanupRecord[Problem]]]

    def __init__(
        out self,
        var gate: SharedSlot[Gate],
        mode: Int,
        var cleanup: Reservation[CleanupRecord[Problem]],
    ):
        self.gate = gate^
        self.mode = mode
        self.entered = False
        self.done = False
        self.cleanup = cleanup^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Value, Problem]]:
        if self.done:
            return None
        if not self.entered:
            self.entered = True
            _ = self.gate._unsafe_mut_pointer()[].entered.fetch_add(1)
        if context.interrupted():
            self.done = True
            var failures = CleanupCustody[Problem]()
            failures.append(
                ReadyCleanup[Problem](
                    self.cleanup.take(),
                    CleanupFailure[Problem].failure(Problem(83)),
                )
            )
            return Exit[Value, Problem].failure(
                Self.E.finalization_failed(
                    Finalization(
                        primary=PrimaryOutcome[Problem].interrupted(),
                        transferred_cleanups=failures^,
                    )
                )
            )
        if self.gate.value().entered.load() < 2 or self.mode == 0:
            return None
        self.done = True
        if self.mode == 2:
            return Exit[Value, Problem].failure(Self.E.expected(Problem(17)))
        return Exit[Value, Problem].success(Value(22))

    def request_interrupt(mut self):
        pass

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .interrupted()

    def __deinit__(deinit self):
        _ = self.gate._unsafe_mut_pointer()[].retired.fetch_add(1)


def make_work(
    capture: Tuple[SharedSlot[Gate], Int],
    mut env: Environment,
    context: RunContext,
) raises MemoryError -> Work:
    _ = capture[0]._unsafe_mut_pointer()[].factories.fetch_add(1)
    return Work(
        capture[0].try_clone(),
        capture[1],
        context.cleanup_memory(env.memory()).reserve[CleanupRecord[Problem]](),
    )


def scenario(failed: Bool) raises:
    var memory = PreparedMemory(2048, 65536)
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var env = Environment(
        memory.try_clone(), MAXCPUProvider[1](contexts^, memory)
    )
    var construction = EffectConstruction[Problem, Environment](
        memory.try_clone(), capacity
    )
    var gate = (
        memory.reserve[Gate]()
        .initialize(Gate(Atomic(0), Atomic(0), Atomic(0)))
        .share()
    )
    var left = Effect[Value, Problem, Environment].pending_reason_with_storage[
        Tuple[SharedSlot[Gate], Int], Work, make_work
    ](construction, (gate.try_clone(), 0))
    var right = Effect[Value, Problem, Environment].pending_reason_with_storage[
        Tuple[SharedSlot[Gate], Int], Work, make_work
    ](construction, (gate.try_clone(), 2 if failed else 1))
    var plan = MemoryPlan(8 * 1024 * 1024)
    var cleanup_frames = PreparedMemory(32, 65536)
    var cleanup = PreparedCleanupConfig[Problem].new(
        PreparedCleanupPool[Problem].prepare(plan, 8, 8), cleanup_frames^
    )
    var pool = PreparedScopePool[Problem].prepare(
        plan, 1, PreparedScopeLimits(2, 1), memory
    )
    pool = pool^.with_cleanup(cleanup^)
    var checked = pool.checkout(application=memory)
    var scope = checked.handle()
    var owner = checked^.into_owner()
    var race = race_effects_with_storage(construction, scope, left^, right^)
    var outcome = race._unsafe_run_exit(env)
    var observed = False
    try:
        _ = outcome^.take()
    except reason:
        var details: Finalization[Problem]
        try:
            details = reason^.take_finalization()
        except other:
            raise Error("expected loser cleanup")
        var primary, cleanups = details^._take_parts()
        if failed:
            var primary_reason = primary^.into_reason()
            var problem: Problem
            try:
                problem = primary_reason.take().take_expected()
            except other:
                raise Error("expected winning problem")
            assert_equal(problem.code, 17)
        else:
            assert_true(primary.is_success())
        assert_equal(cleanups.count(), 1)
        var cleanup = cleanups.pop()
        var cleanup_reason = cleanup.take().into_reason()
        var cleanup_problem: Problem
        try:
            cleanup_problem = cleanup_reason^.take_expected()
        except other:
            raise Error("expected losing cleanup")
        assert_equal(cleanup_problem.code, 83)
        observed = True
    assert_true(observed)
    assert_equal(gate.value().entered.load(), 2)
    assert_equal(gate.value().retired.load(), 2)
    var report = owner.close_collect(PrimaryOutcome[Problem].succeeded())
    assert_true(not report.has_failures())
    _ = report^
    _ = owner^


struct ApplicationRegion:
    pass


struct ConstructionRegion:
    pass


struct ControlRegion:
    pass


struct WorkRegion:
    pass


struct CleanupRegion:
    pass


def selected_capacity(error: MemoryError) -> Problem:
    return Problem(700 + error.code)


@fieldwise_init
struct FramedPolicy(FailurePolicy):
    comptime E = Problem

    def refusal(self, var reason: Refusal) -> Problem:
        return Problem(-reason.code)

    def interruption(self) -> Problem:
        return Problem(-20)

    def provider_failure(self, reason: ProviderFailure) -> Problem:
        return Problem(-30)

    def defect(self, var reason: Defect) -> Problem:
        return Problem(-40)

    def finalization(self, var reason: Finalization[Problem]) -> Problem:
        if not reason.primary.is_success() or reason.cleanups.count() != 1:
            return Problem(-50)
        var record = reason.cleanups.pop()
        var failure = record.take().into_reason()
        try:
            var problem = failure^.take_expected()
            return Problem(1000 + problem.code)
        except other:
            return Problem(-51)


def selected_frames(refused: Bool) raises:
    var plan = MemoryPlan(32 * 1024 * 1024)
    var application_region = plan.partition(Partition[ApplicationRegion](0, 8))
    var construction_region = plan.partition(
        Partition[ConstructionRegion](32, 65536)
    )
    var control_region = plan.partition(Partition[ControlRegion](8, 65536))
    var work_region = plan.partition(
        Partition[WorkRegion](3 if refused else 256, 65536)
    )
    var cleanup_region = plan.partition(Partition[CleanupRegion](32, 65536))
    var application = application_region.select(
        RegionKey[ApplicationRegion]()
    ).try_clone()
    var recipes = construction_region.select(
        RegionKey[ConstructionRegion]()
    ).try_clone()
    var controls = control_region.select(RegionKey[ControlRegion]()).try_clone()
    var work = work_region.select(RegionKey[WorkRegion]()).try_clone()
    var cleanup_frames = cleanup_region.select(
        RegionKey[CleanupRegion]()
    ).try_clone()
    var frames = RunFrames(work.try_clone(), cleanup_frames.try_clone())
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var env = Environment(
        application.try_clone(), MAXCPUProvider[1](contexts^, controls)
    )
    var construction = EffectConstruction[Problem, Environment](
        recipes.try_clone(), selected_capacity
    )
    var gate = (
        controls.reserve[Gate]()
        .initialize(Gate(Atomic(0), Atomic(0), Atomic(0)))
        .share()
    )
    var left = Effect[Value, Problem, Environment].pending_reason_with_storage[
        Tuple[SharedSlot[Gate], Int], Work, make_work
    ](construction, (gate.try_clone(), 0))
    var right = Effect[Value, Problem, Environment].pending_reason_with_storage[
        Tuple[SharedSlot[Gate], Int], Work, make_work
    ](construction, (gate.try_clone(), 1))
    var cleanup = PreparedCleanupConfig[Problem].new(
        PreparedCleanupPool[Problem].prepare(plan, 8, 8),
        cleanup_frames.try_clone(),
    )
    var pool = PreparedScopePool[Problem].prepare(
        plan, 1, PreparedScopeLimits(2, 1), controls
    )
    pool = pool^.with_cleanup(cleanup^)
    var checked = pool.checkout(application=application)
    var scope = checked.handle()
    var owner = checked^.into_owner()
    var race = race_effects_with_storage(construction, scope, left^, right^)
    var sealed = plan^.seal()
    var result = race.run_with_frames(env, frames, FramedPolicy())
    var code = result.visit(
        lambda (value: Value) -> Int: value.number,
        lambda (error: Problem) -> Int: error.code,
    )
    assert_equal(code, 700 + MemoryError.NoSlot if refused else 1083)
    assert_equal(application.usage().attempts, 0)
    assert_equal(gate.value().factories.load(), 0 if refused else 2)
    assert_equal(gate.value().entered.load(), 0 if refused else 2)
    assert_equal(gate.value().retired.load(), 0 if refused else 2)
    if refused:
        # Outer output/frame and the race witness fit; child admission does not.
        assert_equal(work.usage().attempts, 4)
        assert_equal(work.usage().rejected(MemoryError.NoSlot), 1)
        assert_equal(cleanup_frames.usage().attempts, 1)
    else:
        assert_true(work.usage().attempts > 0)
        assert_true(cleanup_frames.usage().attempts > 0)
    assert_equal(sealed.report().native_blocks, 1)
    var report = owner.close_collect(PrimaryOutcome[Problem].succeeded())
    assert_true(not report.has_failures())
    _ = report^
    _ = result^
    _ = race^
    _ = owner^
    _ = scope^
    _ = pool^
    _ = construction^
    _ = env^
    _ = frames^
    _ = gate^
    assert_equal(application.usage().active, 0)
    assert_equal(work.usage().active, 0)
    assert_equal(cleanup_frames.usage().active, 0)
    assert_equal(recipes.usage().active, 0)
    assert_equal(controls.usage().active, 0)


def main() raises:
    scenario(False)
    scenario(True)
    selected_frames(False)
    selected_frames(True)
