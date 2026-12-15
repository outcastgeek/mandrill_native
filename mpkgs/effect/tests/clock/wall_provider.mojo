"""Retained direct reads and R-selected pending wall-clock Effects."""
from std.testing import assert_equal, assert_false, assert_true
from effect.core.computation import (
    Effect,
    EffectConstruction,
    Exit,
    HasMemory,
    _GraphState,
)
from effect.core.outcome import (
    Outcome,
    FailureReason,
    FailurePolicy,
    Defect,
    Refusal,
    ProviderFailure,
    Finalization,
    PrimaryOutcome,
    CleanupFailure,
    CleanupRecord,
    ReadyCleanup,
    classify,
)
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.runtime.poll import PendingOperation, RunContext
from effect.time.duration import (
    UtcMillis,
    TimeError,
    WallClock,
    HasWallClock,
    TestWallClock,
    wall_now,
)


@fieldwise_init
struct Environment[C: WallClock & Deinitable](HasWallClock):
    comptime WallClockType = Self.C
    var storage: PreparedMemory
    var clock: Self.C

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def wall_clock(ref self) -> ref[self] Self.C:
        return self.clock


def time_memory(error: MemoryError) -> TimeError:
    return TimeError(100 + error.code)


def retained_read() raises:
    var owners = PreparedMemory(2, 512)
    var recipes = PreparedMemory(2, 512)
    var clock = TestWallClock(owners, UtcMillis(10))
    var other = Environment[TestWallClock](
        PreparedMemory(1, 512), TestWallClock(owners, UtcMillis(90))
    )
    var construction = EffectConstruction[
        TimeError, Environment[TestWallClock]
    ].from_pool(recipes, time_memory)
    var direct = clock.now_effect[Environment[TestWallClock]](construction)
    clock.set(UtcMillis(20))
    for expected in range(20, 22):
        var context = RunContext()
        var result = direct._unsafe_run_exit(other, context)
        var measured: Int64
        try:
            measured = result^.take().value()
        except reason:
            raise Error("direct retained wall-clock read failed")
        assert_equal(measured, Int64(expected))
        clock.set(UtcMillis(Int64(expected + 1)))
    assert_equal(other.clock.instant().value(), Int64(90))
    assert_equal(other.memory().usage().active, 0)


@fieldwise_init
struct Capture(Movable):
    var value: Int64
    var kind: Int
    var cleanup: PreparedMemory


@fieldwise_init
struct Reading(PendingOperation):
    comptime A = UtcMillis
    comptime E = FailureReason[Int]
    var capture: Capture
    var waited: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[UtcMillis, Int]]:
        if not self.waited:
            self.waited = True
            return None
        if self.capture.kind == 1:
            return Exit[UtcMillis, Int].failure(FailureReason[Int].expected(77))
        if self.capture.kind == 2:
            return Exit[UtcMillis, Int].failure(
                FailureReason[Int].defected(Defect(78, "wall-clock provider"))
            )
        if self.capture.kind == 3 or context.interrupted():
            return Exit[UtcMillis, Int].failure(
                FailureReason[Int].interrupted()
            )
        if self.capture.kind == 4:
            return Exit[UtcMillis, Int].failure(
                FailureReason[Int].provider_failed(ProviderFailure(1, 79))
            )
        if self.capture.kind == 5:
            try:
                var slot = self.capture.cleanup.reserve[CleanupRecord[Int]]()
                var report = Finalization[Int](
                    PrimaryOutcome[Int].failed(77),
                    ReadyCleanup[Int](slot^, CleanupFailure[Int].failure(80)),
                )
                return Exit[UtcMillis, Int].failure(
                    FailureReason[Int].finalization_failed(report^)
                )
            except error:
                return Exit[UtcMillis, Int].failure(
                    FailureReason[Int].expected(-error.code)
                )
        return Exit[UtcMillis, Int].success(UtcMillis(self.capture.value))

    def cancelled(self) -> FailureReason[Int]:
        return FailureReason[Int].interrupted()

    def driver_lost(self) -> FailureReason[Int]:
        return FailureReason[Int].defected(Defect(81, "wall-clock driver lost"))


def pending[
    R: HasMemory
](
    capture: Capture, mut environment: R, context: RunContext
) raises MemoryError -> Reading:
    return Reading(
        Capture(capture.value, capture.kind, capture.cleanup.try_clone()), False
    )


def capacity(error: MemoryError) -> Int:
    return -error.code


@fieldwise_init
struct PendingClock(WallClock):
    comptime Failure = Int
    var calls: SharedSlot[Int]
    var value: Int64
    var kind: Int

    def now(self) -> Outcome[UtcMillis, Int]:
        return Outcome[UtcMillis, Int].failure(-999)

    def now_effect[
        R: HasMemory
    ](self, construction: EffectConstruction[Self.Failure, R]) -> Effect[
        UtcMillis, Self.Failure, R
    ]:
        # SAFETY: provider factories in this fixture are invoked serially.
        self.calls._unsafe_mut_pointer()[] += 1
        var cleanup: PreparedMemory
        try:
            cleanup = construction.memory().try_clone()
        except error:
            return Effect[UtcMillis, Int, R].refused(
                error^, construction._on_memory
            )
        return Effect[UtcMillis, Int, R].pending_reason_with_storage[
            Capture, Reading, pending[R]
        ](construction, Capture(self.value, self.kind, cleanup^))


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -20

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -30

    def defect(self, var reason: Defect) -> Int:
        return -40

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -50 - reason.cleanups.count()


def selected_pending() raises:
    var counters = PreparedMemory(1, 512)
    var calls = counters.reserve[Int]().initialize(0).share()
    var recipes = PreparedMemory(2, 512)
    var program = wall_now[Environment[PendingClock], capacity](recipes)
    var env = Environment[PendingClock](
        PreparedMemory(12, 2048), PendingClock(calls.try_clone(), 42, 0)
    )
    var starved = Environment[PendingClock](
        PreparedMemory(0, 512), PendingClock(calls.try_clone(), 99, 0)
    )
    assert_equal(calls.value(), 0)
    var denied_context = RunContext()
    var denied = program._unsafe_run_exit(starved, denied_context)
    var denied_code = 0
    try:
        _ = denied^.take()
    except reason:
        denied_code = classify[Policy](reason^, Policy())
    assert_equal(denied_code, -MemoryError.NoSlot)
    assert_equal(calls.value(), 0)
    for kind in range(6):
        env.clock.kind = kind
        env.clock.value = Int64(42 + kind)
        var state = _GraphState[UtcMillis, Int, Environment[PendingClock]]()
        var context = RunContext()
        assert_false(Bool(state._unsafe_poll(program, env, context)))
        assert_equal(calls.value(), kind + 1)
        var completed = state._unsafe_poll(program, env, context)
        assert_true(Bool(completed))
        var result = completed.take()
        var code = 0
        var measured = Int64(0)
        try:
            measured = result^.take().value()
        except reason:
            code = classify[Policy](reason^, Policy())
        if kind == 0:
            assert_equal(code, 0)
            assert_equal(measured, Int64(42))
        elif kind == 1:
            assert_equal(code, 77)
        elif kind == 2:
            assert_equal(code, -40)
        elif kind == 3:
            assert_equal(code, -20)
        elif kind == 4:
            assert_equal(code, -30)
        else:
            assert_equal(code, -51)
        assert_equal(env.memory().usage().active, 0)


def main() raises:
    retained_read()
    selected_pending()
