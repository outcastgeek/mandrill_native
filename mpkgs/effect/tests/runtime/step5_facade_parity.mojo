"""Step 5 parity verification for Fiber, Scope, Clock, NativeContext, Runtime, DSL, and root facade."""
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    Effect,
    EffectConstruction,
    Exit,
    HasMemory,
    Outcome,
    FailurePolicy,
    FailureReason,
    PrimaryOutcome,
    PrimaryOutcomeRef,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    OutcomeStatus,
    FiberStatus,
    CleanupFailures,
    CleanupUnwinds,
    EffectEnvironment,
    DynamicRunContract,
    Bindable,
    MacroContext,
    Workflow,
    MemoryPlan,
    MemoryLayout,
    PreparedMemory,
    MemoryError,
    PreparedCleanupDemand,
    Scope,
    PreparedScope,
    ScopePermit,
    PreparedScopePermit,
    PreparedScopeCloseDemand,
    PreparedScopeAdmissionError,
    PreparedScopeTargetMismatch,
    TargetMismatch,
    Release,
    PreparedReleasePlan,
    PreparedCheckpoint,
    PreparedResourceDemand,
    PreparedResourcePlan,
    PreparedFutureResourcePlan,
    ScopedBody,
    CombineSampling,
    PreparedClockCapacity,
    PreparedTestClock,
    ClockFuture,
    TestClockAdvance,
    PreparedClockAdvance,
    PreparedClockError,
    PreparedClockTick,
    PreparedClockWait,
    Duration,
    NativeContext,
    PollScope,
    PollInstrumentation,
    PreparedPollHook,
    PreparedPollInstrumentation,
    CpuExecutor,
    BlockingExecutor,
    HasCpuExecutor,
    HasBlockingExecutor,
    TaskSpawner,
    ConstructionShape,
    PreparedConstructionPool,
    ReservedOnce,
    PreparedContextualFutureLayouts,
    PreparedContextualFutureReservation,
    PreparedOutput,
    PreparedRunDemand,
    PreparedRunPlan,
    PreparedRunContext,
    PreparedNativeReservation,
    PreparedNativeFuture,
    LeasedRunResult,
    SchemaIssue,
    ParsePolicy,
    JsonValue,
    Cron,
    PoolCapacity,
    PreparedAtomicRef,
)
from effect.runtime.poll import RunContext
from effect.runtime.trace import TraceContext


@fieldwise_init
struct Env(EffectEnvironment):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def mem_err(error: MemoryError) -> Int:
    return error.code


struct IntPolicy(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return reason.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -2

    def defect(self, var reason: Defect) -> Int:
        return -3

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -4


@fieldwise_init
struct CountingHook(PreparedPollHook):
    var entered: Int

    def on_poll_enter(self, trace: TraceContext):
        _ = trace

    def on_poll_exit(self, trace: TraceContext):
        _ = trace


def main() raises:
    # 1. OutcomeStatus / FiberStatus / PrimaryOutcomeRef / CleanupFailures / CleanupUnwinds
    var ok_exit = Exit[Int, Int].success(42)
    var ok_status = OutcomeStatus.of(ok_exit)
    assert_true(ok_status.is_succeeded())
    var fstatus: FiberStatus = ok_status
    assert_equal(fstatus, FiberStatus.Succeeded)
    _ = ok_exit^

    var primary = PrimaryOutcome[Int].succeeded()
    var pref = PrimaryOutcomeRef(primary)
    assert_true(pref.is_succeeded())

    var failures = CleanupFailures[Int]()
    assert_true(failures.is_empty())
    var it = failures^.into_iter()
    assert_equal(it.remaining(), 0)
    _ = it^

    var unwinds = CleanupUnwinds()

    def noop() raises -> None:
        pass

    unwinds.capture(noop)
    assert_false(unwinds.has_failure())
    unwinds^.finish()

    # 2. DSL / Workflow / MacroContext / DynamicRunContract
    var plan = MemoryPlan(2 * 1024 * 1024)
    var work = PreparedMemory(64, 4096)
    var construction = EffectConstruction[Int, Env](work.try_clone(), mem_err)
    var env = Env(work.try_clone())
    var ctx = MacroContext[Int, Env](work.try_clone())
    var bound = ctx.bind(
        Effect[Int, Int, Env].from_result_once_with_storage(
            construction, .success(99)
        )
    )
    var wf = Workflow[Int, Int, Env].from_effect(bound^)
    assert_equal(wf.run(env, IntPolicy()).take(), 99)
    var contract = DynamicRunContract(16, 4, 8)
    assert_true(contract.is_bounded())
    _ = ctx^

    # 3. Scope / Release / TargetMismatch / Demand types
    var cd = PreparedCleanupDemand.for_error[Int](4, 2)
    assert_true(cd.storage_bytes > 0)
    var scd = PreparedScopeCloseDemand.for_scope[Int](2, 2)
    assert_true(scd.storage_bytes > 0)
    var sadm = PreparedScopeAdmissionError.closed()
    assert_true(sadm.is_closed())
    var tm = TargetMismatch[Int](PreparedScopeTargetMismatch(1, 2), 55)
    assert_equal(tm^.into_value(), 55)
    var rplan = PreparedResourcePlan[Int, Int].for_type(MemoryLayout.of[Int]())
    assert_equal(rplan.demand.scope_entries, 1)
    var frplan = PreparedFutureResourcePlan[Int, Int].for_type(
        MemoryLayout.of[Int]()
    )
    assert_equal(frplan.demand.scope_entries, 1)

    # 4. Clock & Schedule CombineSampling
    assert_equal(CombineSampling.PreserveLeft, CombineSampling.PreserveLeft)
    var cap = PreparedClockCapacity(4, 2)
    var clock: PreparedTestClock
    try:
        clock = PreparedTestClock.prepare(plan, Duration(0), cap)
    except error:
        raise Error("clock prepare failed")
    assert_equal(clock.now().subsec_nanoseconds(), 0)

    # 5. PreparedConstructionPool, ReservedOnce, PreparedOutput, PreparedRunPlan, PollInstrumentation
    var pool = PreparedConstructionPool.prepare(
        plan, ConstructionShape(4, 128, 64)
    )
    var vacancy = pool.reserve[Int]()
    var site = vacancy^.initialize(123)
    assert_equal(site.value(), 123)
    _ = site^

    var ro = ReservedOnce[Int].reserve(work).initialize(77)
    var taken = ro.take()
    assert_equal(taken.take(), 77)
    assert_false(Bool(ro.take()))

    var out = (
        PreparedOutput[Int, Int]
        .reserve(work)
        .initialize(Exit[Int, Int].success(88))
    )
    var view = out.view()
    assert_true(view.value().is_success())
    _ = view^
    _ = out^

    var run_plan = PreparedRunPlan.prepare(
        plan, PreparedRunDemand(8, 256, 4, 256)
    )
    var rctx = PreparedRunContext.new(run_plan.frames)
    _ = rctx^
    _ = run_plan^

    var layouts = PreparedContextualFutureLayouts.for_types[Int, Int, Int]()
    assert_true(layouts.pending_frame.size() > 0)
    var inst = PreparedPollInstrumentation[CountingHook](CountingHook(0))
    inst.enter(TraceContext())
    inst.exit(TraceContext())
