from effect.time.clock import MonotonicClock, clock_now
from effect.core.computation import HasMemory
from effect.memory.storage import MemoryError, PreparedMemory
from effect.core.outcome import (
    Defect,
    FailurePolicy,
    Finalization,
    ProviderFailure,
    Refusal,
)
from effect.time.schedule import Duration, HasClock, TestClock
from std.testing import assert_equal, assert_true
from std.time import sleep


def main() raises:
    var exact = Duration.from_nanoseconds(1_000_000_001)
    assert_equal(exact.seconds(), 1)
    assert_equal(exact.subsec_nanoseconds(), 1)
    var platform = MonotonicClock()
    var first = platform.now()
    sleep(0.001)
    var second = platform.now()
    var elapsed = second.checked_sub(first)
    assert_true(Duration() < elapsed)
    selected_clock()


@fieldwise_init
struct Environment(HasClock, HasMemory):
    comptime ClockType = TestClock
    var frames: PreparedMemory
    var selected: TestClock

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def clock(ref self) -> ref[self] TestClock:
        return self.selected


def refusal(error: MemoryError) -> Int:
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
        return -3

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -4


def selected_clock() raises:
    var construction = PreparedMemory(2, 512)
    var reading = clock_now[Environment, Int, refusal](construction)
    var first = Environment(PreparedMemory(1, 512), TestClock(Duration(3)))
    var second = Environment(PreparedMemory(1, 512), TestClock(Duration(9)))
    first.selected.advance(Duration(4))
    assert_equal(reading.run(first, Errors()).take().seconds(), 7)
    assert_equal(reading.run(second, Errors()).take().seconds(), 9)

    var no_frames = Environment(PreparedMemory(0, 512), TestClock())
    var exhausted = reading.run(no_frames, Errors())
    var error_code = 0
    try:
        _ = exhausted^.take()
    except error:
        error_code = error
    assert_equal(error_code, MemoryError.NoSlot)
