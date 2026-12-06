from std.testing import assert_equal, assert_true
from effect.time.schedule import (
    Duration,
    GrowthFactor,
    Schedule,
    ScheduleError,
    ScheduleContinue,
    TestClock,
    HasClock,
    elapsed,
    elapsed_in,
    deadline_in,
)


def main() raises:
    var recurs = Schedule.recurs(2)
    var first = continuing(recurs)
    assert_equal(first.output, 0)
    assert_equal(first.delay.seconds(), 0)
    var second = continuing(first.next)
    assert_equal(second.output, 1)
    assert_equal(stopped(second.next), 2)
    assert_equal(stopped(Schedule.recurs(0)), 0)
    var spaced = continuing(Schedule.spaced(Duration(4)))
    assert_equal(spaced.delay.seconds(), 4)
    assert_equal(continuing(spaced.next).output, 1)
    var factor: GrowthFactor
    try:
        factor = GrowthFactor(2.0)
    except error:
        raise Error("valid growth rejected")
    var exponential = Schedule.exponential(Duration(3), factor)
    var step = continuing(exponential)
    assert_equal(step.delay.seconds(), 3)
    step = continuing(step.next)
    assert_equal(step.delay.seconds(), 6)
    step = continuing(step.next)
    assert_equal(step.delay.seconds(), 12)
    assert_equal(continuing(recurs).output, 0)
    assert_equal(factor_error(0.5), ScheduleError.InvalidSchedulePolicy)
    assert_equal(
        factor_error(Float64(from_bits=UInt64(0x7FF0000000000000))),
        ScheduleError.InvalidSchedulePolicy,
    )
    assert_equal(
        factor_error(Float64(from_bits=UInt64(0x7FF8000000000000))),
        ScheduleError.InvalidSchedulePolicy,
    )
    assert_equal(factor_error(1.0), 0)
    var exhausted = Schedule.spaced(Duration())
    exhausted._index = UInt.max
    assert_equal(invalid_code(exhausted), ScheduleError.ScheduleCountOverflow)
    var last = Schedule.recurs(UInt.max)
    last._index = UInt.max
    assert_equal(stopped(last), UInt.max)
    var checkpoint = Schedule.exponential(Duration(UInt64(1) << 63), factor)
    assert_equal(invalid_code(checkpoint), ScheduleError.ClockDeadlineOverflow)
    checkpoint._index = UInt.max
    assert_equal(invalid_code(checkpoint), ScheduleError.ScheduleCountOverflow)
    var environment = Environment(TestClock(Duration(13)))
    assert_equal(environment.clock().now(), Duration(13))
    var from_environment: Duration
    try:
        from_environment = elapsed_in(environment, Duration(3))
    except error:
        raise Error("valid environment clock elapsed time rejected")
    assert_equal(from_environment, Duration(10))
    try:
        from_environment = deadline_in(environment, Duration(17))
    except error:
        raise Error("valid environment clock deadline rejected")
    assert_equal(from_environment, Duration(30))
    var environment_decision = recurs.step_in(environment, Duration(3))
    assert_true(environment_decision.continued())
    environment_decision = exhausted.step_in(environment, Duration(14))
    guard case .some(backwards) = environment_decision.invalid() else:
        raise Error("backwards environment clock was accepted")
    assert_equal(backwards.code, ScheduleError.ClockDeadlineOverflow)
    assert_equal(exhausted._index, UInt.max)
    var clock = TestClock(Duration(13))
    var clock_error = 0
    try:
        clock.advance(Duration(17))
    except error:
        clock_error = error.code
    assert_equal(clock_error, 0)
    assert_equal(clock.now(), Duration(30))
    var observation = Duration()
    try:
        observation = elapsed(clock, Duration(13))
    except error:
        clock_error = error.code
    assert_equal(observation, Duration(17))
    try:
        _ = elapsed(clock, Duration(31))
    except error:
        clock_error = error.code
    assert_equal(clock_error, ScheduleError.ClockDeadlineOverflow)
    var maximum_clock = TestClock(Duration.maximum())
    try:
        maximum_clock.advance(Duration(1))
    except error:
        clock_error = error.code
    assert_equal(maximum_clock.now(), Duration.maximum())
    assert_equal(clock_error, ScheduleError.ClockDeadlineOverflow)
    var normalized: Duration
    try:
        normalized = Duration.new(2, 3_000_000_013)
        observation = normalized.checked_sub(Duration(3))
    except error:
        raise Error("valid normalized arithmetic rejected")
    assert_equal(normalized.seconds(), 5)
    assert_equal(normalized.subsec_nanoseconds(), 13)
    assert_equal(observation.seconds(), 2)
    assert_equal(observation.subsec_nanoseconds(), 13)
    print("schedule runtime passed")


def continuing(schedule: Schedule) raises -> ScheduleContinue:
    guard case .some(step) = schedule.step().continued() else:
        raise Error("expected Continue")
    return step


def stopped(schedule: Schedule) raises -> UInt:
    guard case .some(output) = schedule.step().stopped() else:
        raise Error("expected Stop")
    return output


def factor_error(value: Float64) -> Int:
    try:
        _ = GrowthFactor(value)
    except error:
        return error.code
    return 0


def invalid_code(schedule: Schedule) raises -> Int:
    guard case .some(error) = schedule.step().invalid() else:
        raise Error("expected Invalid")
    return error.code


@fieldwise_init
struct Environment(HasClock):
    comptime ClockType = TestClock
    var selected: TestClock

    def clock(ref self) -> ref[self] TestClock:
        return self.selected
