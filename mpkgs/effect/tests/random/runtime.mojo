from std.math import inf, nan
from std.random.philox import Random as Philox
from std.testing import assert_equal

from effect.memory.storage import MemoryError, PreparedMemory
from effect.core.outcome import (
    Defect,
    FailurePolicy,
    Finalization,
    ProviderFailure,
    Refusal,
)
from effect.time.random import (
    HasRandom,
    PhiloxRandom,
    Random,
    RandomFn,
    UnitInterval,
    random_sample,
)
from effect.time.jitter import JitteredSchedule, JitterDecision
from effect.time.schedule import (
    Duration,
    HasClock,
    Schedule,
    ScheduleError,
    TestClock,
)
from effect.core.capture import require_owned_capture
from effect.concurrent.deferred import Deferred


@fieldwise_init
struct Environment[Source: Random](HasClock, HasRandom):
    comptime RandomType = Self.Source
    comptime ClockType = TestClock
    var frames: PreparedMemory
    var source: Self.Source
    var time: TestClock

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def random[origin: MutOrigin](ref[origin] self) -> ref[origin] Self.Source:
        return self.source

    def clock(ref self) -> ref[self] TestClock:
        return self.time


def on_memory(error: MemoryError) -> Int:
    return error.code


struct Errors(FailurePolicy):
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
        return reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -3


def checked(value: Float64) raises:
    var code = 0
    try:
        _ = UnitInterval(value)
    except error:
        code = error.code
    assert_equal(code, UnitInterval.InvalidSample)


def from_state(mut value: Int) raises Defect -> UnitInterval:
    value += 1
    if value == 2:
        raise Defect(42, "injected provider failure")
    return UnitInterval(0.5)


def main() raises:
    require_owned_capture[PhiloxRandom]()
    require_owned_capture[Deferred[Int, Int]]()
    var lower: UnitInterval
    var upper: UnitInterval
    try:
        lower = UnitInterval(0)
        upper = UnitInterval(1)
    except error:
        raise Error("unit interval rejected an endpoint")
    assert_equal(lower.get(), 0)
    assert_equal(upper.get(), 1)
    checked(-0.01)
    checked(1.01)
    checked(inf[.float64]())
    checked(nan[.float64]())

    var construction = PreparedMemory(4, 512)
    var sample = random_sample[Environment[PhiloxRandom], Int, on_memory](
        construction
    )
    var reference = Philox(seed=81)
    var first = Environment[PhiloxRandom](
        PreparedMemory(1, 512), PhiloxRandom(81), TestClock()
    )
    var second = Environment[PhiloxRandom](
        PreparedMemory(1, 512), PhiloxRandom(81), TestClock()
    )
    var expected = Float64(reference.step_uniform()[0])
    assert_equal(sample.run(first, Errors()).take().get(), expected)
    assert_equal(sample.run(second, Errors()).take().get(), expected)
    assert_equal(
        sample.run(first, Errors()).take().get(),
        Float64(reference.step_uniform()[0]),
    )

    comptime Scripted = RandomFn[Int, from_state]
    var scripted = random_sample[Environment[Scripted], Int, on_memory](
        construction
    )
    var exhausted = Environment[Scripted](
        PreparedMemory(0, 512), Scripted(0), TestClock()
    )
    var code = 0
    try:
        _ = scripted.run(exhausted, Errors()).take()
    except error:
        code = error
    assert_equal(code, MemoryError.NoSlot)
    assert_equal(exhausted.source.state, 0)
    var supplied = Environment[Scripted](
        PreparedMemory(1, 512), Scripted(0), TestClock()
    )
    assert_equal(scripted.run(supplied, Errors()).take().get(), 0.5)
    try:
        _ = scripted.run(supplied, Errors()).take()
    except error:
        code = error
    assert_equal(code, 42)
    print(
        "random: validated samples, independent stdlib Philox states, deferral,"
        " refusal and typed defect passed"
    )
    jitter()


def jitter() raises:
    comptime Scripted = RandomFn[Int, from_state]
    var configured: JitteredSchedule
    var schedule = Schedule.spaced(Duration(2))
    try:
        configured = JitteredSchedule(schedule, 1.0, 2.0)
    except error:
        raise Error("valid jitter bounds rejected")

    var invalid = 0
    try:
        _ = JitteredSchedule(schedule, 2.0, 1.0)
    except error:
        invalid = error.code
    assert_equal(invalid, ScheduleError.InvalidSchedulePolicy)

    var caller = Environment[Scripted](
        PreparedMemory(0, 512), Scripted(0), TestClock()
    )
    var stale: JitterDecision
    var decision: JitterDecision
    try:
        stale = configured.step_in(caller, Duration(1))
        decision = configured.step_in(caller, Duration())
    except error:
        raise Error("unexpected provider failure")
    assert_equal(caller.source.state, 1)
    if case .some(error) = stale.invalid():
        assert_equal(error.code, ScheduleError.ClockDeadlineOverflow)
    else:
        raise Error("backwards elapsed time should be rejected")
    if case .some(next) = decision.continued():
        assert_equal(next.output, 0)
        assert_equal(next.delay.seconds(), 3)
        var defect = 0
        try:
            _ = next.next.step_in(caller, Duration())
        except error:
            defect = error.code
        assert_equal(defect, 42)
        var resumed: JitterDecision
        try:
            resumed = next.next.step_in(caller, Duration())
        except error:
            raise Error("jitter continuation should be reusable")
        if case .some(continued) = resumed.continued():
            assert_equal(continued.output, 1)
            assert_equal(continued.delay.seconds(), 3)
        else:
            raise Error("continuation lost its jitter policy")
    else:
        raise Error("expected jittered continuation")
    print(
        "jitter: bounds, elapsed-time order, exact scaled delay and retained"
        " continuation passed"
    )
