"""Prepared schedule admission, retained outcomes, native driving and retirement."""
from std.atomic import Atomic
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_true, assert_false
from effect.core.computation import Exit
from effect.core.outcome import (
    Outcome,
    FailureReason,
    Defect,
    Finalization,
    CleanupFailure,
    Refusal,
    ProviderFailure,
)
from effect.memory.storage import (
    MemoryPlan,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotLease,
)
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.async_run import owned_run, drive_run, observe_run
from effect.time.schedule import Duration
from effect.time.clock_wait import PreparedClock
from effect.time.policies.prepared import (
    PreparedSchedule,
    PreparedScheduleAttempt,
    PreparedScheduleTransition,
)


@fieldwise_init
struct Counts(Movable):
    var initials: Atomic[Int64]
    var attempts: Atomic[Int64]
    var transitions: Atomic[Int64]


@fieldwise_init
struct State(Movable):
    var round: Int
    var owned: Optional[SlotLease[Int]]


@fieldwise_init
struct Problem(Movable):
    var code: Int
    var owned: Optional[SlotLease[Int]]


@fieldwise_init
struct Initial(Movable, def() -> State):
    var state: SharedSlot[Optional[State]]
    var counts: SharedSlot[Counts]

    def __call__(self) -> State:
        _ = self.counts._unsafe_mut_pointer()[].initials.fetch_add(1)
        return self.state._unsafe_mut_pointer()[].take()


def initial(
    memory: PreparedMemory, payloads: PreparedMemory, counts: SharedSlot[Counts]
) raises MemoryError -> Initial:
    var state = (
        memory.reserve[Optional[State]]()
        .initialize(Optional(State(0, payloads.reserve[Int]().initialize(17))))
        .share()
    )
    return Initial(state^, counts.try_clone())


@fieldwise_init
struct Capacity(Movable, def(MemoryError) -> Problem):
    def __call__(self, error: MemoryError) -> Problem:
        return Problem(90, None)


@fieldwise_init
struct OneAttempt(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Problem]
    var expected: Bool
    var pending: Bool
    var errors: PreparedMemory

    def poll(mut self, mut context: RunContext) -> Optional[Exit[Int, Problem]]:
        if self.pending:
            self.pending = False
            return None
        if context.interrupted():
            return Exit[Int, Problem].failure(self.cancelled())
        if self.expected:
            try:
                return Exit[Int, Problem].failure(
                    Self.E.expected(
                        Problem(7, self.errors.reserve[Int]().initialize(99))
                    )
                )
            except:
                return Exit[Int, Problem].failure(
                    Self.E.expected(Problem(90, None))
                )
        return Exit[Int, Problem].success(42)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.interrupted()


@fieldwise_init
struct Attempts(PreparedScheduleAttempt):
    comptime A = Int
    comptime E = Problem
    comptime Operation = OneAttempt
    var counts: SharedSlot[Counts]
    var errors: PreparedMemory
    var fail_first: Bool
    var next: Int

    def attempt(
        mut self, mut context: RunContext
    ) raises MemoryError -> OneAttempt:
        _ = self.counts._unsafe_mut_pointer()[].attempts.fetch_add(1)
        var expected = self.fail_first and self.next == 0
        self.next += 1
        return OneAttempt(expected, True, self.errors.try_clone())


@fieldwise_init
struct RetryPolicy(
    Movable,
    def(State, Problem, Duration) -> PreparedScheduleTransition[State, Int],
):
    var counts: SharedSlot[Counts]
    var defect: Bool

    def __call__(
        self, state: State, input: Problem, elapsed: Duration
    ) -> PreparedScheduleTransition[State, Int]:
        _ = self.counts._unsafe_mut_pointer()[].transitions.fetch_add(1)
        if self.defect:
            return PreparedScheduleTransition[State, Int].failure(
                Defect(88, "transition refused")
            )
        return PreparedScheduleTransition[State, Int].success(
            (input.code, Optional((Duration(1), State(state.round + 1, None))))
        )


@fieldwise_init
struct RepeatPolicy(
    Movable, def(State, Int, Duration) -> PreparedScheduleTransition[State, Int]
):
    var counts: SharedSlot[Counts]

    def __call__(
        self, state: State, input: Int, elapsed: Duration
    ) -> PreparedScheduleTransition[State, Int]:
        _ = self.counts._unsafe_mut_pointer()[].transitions.fetch_add(1)
        return PreparedScheduleTransition[State, Int].success(
            (input, Optional[Tuple[Duration, State]]())
        )


comptime Retry = PreparedSchedule[State, Problem, Int, RetryPolicy]
comptime Repeat = PreparedSchedule[State, Int, Int, RepeatPolicy]


def success[
    A: Movable & Deinitable, E: Movable & Deinitable
](var result: Outcome[A, E]) raises -> A:
    try:
        return result^.take()
    except:
        raise Error("expected prepared schedule success")


def expected(var result: Exit[Int, Problem]) raises -> Int:
    try:
        _ = result^.take()
    except reason:
        try:
            return reason^.take_expected().code
        except:
            raise Error("expected original schedule error")
    raise Error("expected schedule failure")


def make_clock(memory: PreparedMemory) raises -> PreparedClock:
    try:
        return PreparedClock(memory)
    except:
        raise Error("clock admission refused")


def run_retry(
    plan: MemoryPlan,
    memory: PreparedMemory,
    payloads: PreparedMemory,
    errors: PreparedMemory,
    counts: SharedSlot[Counts],
) raises:
    var schedule = Retry.prepare(
        plan, 1, RetryPolicy(counts.try_clone(), False)
    )
    var clock = make_clock(memory)
    var series = schedule.retry(
        clock,
        memory,
        initial(memory, payloads, counts),
        Attempts(counts.try_clone(), errors.try_clone(), True, 0),
        Capacity(),
    )
    var context = RunContext()
    assert_false(Bool(series.poll(context)))
    assert_equal(schedule.usage().active, 1)
    assert_equal(counts.value().initials.load(), 1)
    var refused = schedule.retry(
        clock,
        memory,
        initial(memory, payloads, counts),
        Attempts(counts.try_clone(), errors.try_clone(), True, 0),
        Capacity(),
    )
    var rejection = refused.poll(context)
    assert_equal(expected(rejection.take()), 90)
    assert_equal(counts.value().initials.load(), 1)
    assert_false(Bool(series.poll(context)))
    assert_equal(clock.pending(), 1)
    assert_equal(errors.usage().active, 1)
    assert_equal(payloads.usage().active, 0)
    assert_equal(schedule.usage().active, 1)
    assert_false(Bool(series.poll(context)))
    try:
        var advance = clock.advance(memory, Duration(1))
        assert_false(advance.poll())
        assert_false(Bool(series.poll(context)))
        assert_equal(errors.usage().active, 0)
        assert_false(Bool(series.poll(context)))
        assert_true(advance.poll())
    except:
        raise Error("prepared clock advance failed")
    var completed = series.poll(context)
    assert_equal(success(completed.take()), 42)
    assert_equal(schedule.usage().active, 0)
    assert_equal(counts.value().attempts.load(), 2)
    assert_equal(counts.value().transitions.load(), 1)


def native_repeat(
    plan: MemoryPlan,
    memory: PreparedMemory,
    payloads: PreparedMemory,
    errors: PreparedMemory,
    counts: SharedSlot[Counts],
) raises:
    var schedule = Repeat.prepare(plan, 1, RepeatPolicy(counts.try_clone()))
    var clock = make_clock(memory)
    var series = schedule.repeat(
        clock,
        memory,
        initial(memory, payloads, counts),
        Attempts(counts.try_clone(), errors.try_clone(), False, 0),
        Capacity(),
    )
    var driver, observer = owned_run(memory, series^)
    var driving = create_raising_task(drive_run(driver))
    var observing = create_raising_task(observe_run(observer))
    var drive_ok = False
    try:
        _ = driving^.wait()
        drive_ok = True
    except:
        pass
    var result: Optional[Exit[Int, Problem]] = None
    try:
        result = observing^.wait()
    except:
        pass
    assert_true(drive_ok)
    assert_true(Bool(result))
    assert_equal(success(result.take()), 42)
    assert_equal(schedule.usage().active, 0)
    assert_equal(payloads.usage().active, 0)


def cancelled_before_initial(
    plan: MemoryPlan,
    memory: PreparedMemory,
    payloads: PreparedMemory,
    errors: PreparedMemory,
    counts: SharedSlot[Counts],
) raises:
    var schedule = Retry.prepare(
        plan, 1, RetryPolicy(counts.try_clone(), False)
    )
    var clock = make_clock(memory)
    var previous_initials = counts.value().initials.load()
    var previous_attempts = counts.value().attempts.load()
    var series = schedule.retry(
        clock,
        memory,
        initial(memory, payloads, counts),
        Attempts(counts.try_clone(), errors.try_clone(), True, 0),
        Capacity(),
    )
    var context = RunContext()
    context.request_cancel()
    var completed = series.poll(context)
    assert_true(completed.take().is_failure())
    assert_equal(counts.value().initials.load(), previous_initials)
    assert_equal(counts.value().attempts.load(), previous_attempts)
    assert_equal(schedule.usage().active, 0)
    assert_equal(payloads.usage().active, 0)


def cleanup_code(value: Finalization[Problem]) -> Int:
    var code = 0

    def inspect(failure: CleanupFailure[Problem]) {mut code}:
        code += failure.visit(
            lambda (error: Problem) -> Int: error.code,
            lambda (error: Defect) -> Int: error.code,
            lambda () -> Int: -1,
            lambda (error: Refusal) -> Int: -2,
            lambda (error: ProviderFailure) -> Int: -3,
        )

    value.cleanups.visit(inspect)
    return (
        value.primary.visit(
            lambda () -> Int: 0,
            lambda (error: Problem) -> Int: error.code,
            lambda (error: Defect) -> Int: -1,
            lambda () -> Int: -2,
            lambda (error: Refusal) -> Int: -3,
            lambda (error: ProviderFailure) -> Int: -4,
        )
        * 100
        + code
    )


def transition_defect(
    plan: MemoryPlan,
    memory: PreparedMemory,
    payloads: PreparedMemory,
    errors: PreparedMemory,
    counts: SharedSlot[Counts],
) raises:
    var schedule = Retry.prepare(plan, 1, RetryPolicy(counts.try_clone(), True))
    var clock = make_clock(memory)
    var series = schedule.retry(
        clock,
        memory,
        initial(memory, payloads, counts),
        Attempts(counts.try_clone(), errors.try_clone(), True, 0),
        Capacity(),
    )
    var context = RunContext()
    assert_false(Bool(series.poll(context)))
    var completed = series.poll(context)
    var outcome = completed.take()
    var code = 0
    try:
        _ = outcome^.take()
    except reason:
        code = reason.visit(
            lambda (error: Problem) -> Int: -1,
            lambda (error: Refusal) -> Int: -2,
            lambda () -> Int: -3,
            lambda (error: ProviderFailure) -> Int: -4,
            lambda (error: Defect) -> Int: -5,
            cleanup_code,
        )
    assert_equal(code, 788)
    assert_equal(schedule.usage().active, 0)
    assert_equal(payloads.usage().active, 0)
    assert_equal(errors.usage().active, 0)


def cancelled_wait(
    plan: MemoryPlan,
    memory: PreparedMemory,
    payloads: PreparedMemory,
    errors: PreparedMemory,
    counts: SharedSlot[Counts],
) raises:
    var schedule = Retry.prepare(
        plan, 1, RetryPolicy(counts.try_clone(), False)
    )
    var clock = make_clock(memory)
    var series = schedule.retry(
        clock,
        memory,
        initial(memory, payloads, counts),
        Attempts(counts.try_clone(), errors.try_clone(), True, 0),
        Capacity(),
    )
    var context = RunContext()
    assert_false(Bool(series.poll(context)))
    assert_false(Bool(series.poll(context)))
    assert_equal(clock.pending(), 1)
    assert_equal(errors.usage().active, 1)
    context.request_cancel()
    var completed = series.poll(context)
    var outcome = completed.take()
    var interrupted = False
    try:
        _ = outcome^.take()
    except reason:
        interrupted = reason.is_interrupted()
    assert_true(interrupted)
    assert_equal(clock.pending(), 0)
    assert_equal(schedule.usage().active, 0)
    assert_equal(errors.usage().active, 0)


def main() raises:
    var plan = MemoryPlan(1024 * 1024)
    var memory = PreparedMemory(64, 4096)
    var payloads = PreparedMemory(2, 128)
    var errors = PreparedMemory(1, 128)
    var counts = (
        memory.reserve[Counts]()
        .initialize(
            Counts(Atomic(Int64(0)), Atomic(Int64(0)), Atomic(Int64(0)))
        )
        .share()
    )
    run_retry(plan, memory, payloads, errors, counts)
    native_repeat(plan, memory, payloads, errors, counts)
    cancelled_before_initial(plan, memory, payloads, errors, counts)
    transition_defect(plan, memory, payloads, errors, counts)
    cancelled_wait(plan, memory, payloads, errors, counts)
