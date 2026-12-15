from effect import (
    Deadline,
    Duration,
    HasWallClock,
    TestWallClock,
    TimeError,
    UtcMillis,
    wall_now,
)
from effect.memory.storage import MemoryError, PreparedMemory
from effect.time.duration import SystemTime
from effect.core.outcome import (
    Defect,
    FailurePolicy,
    Finalization,
    ProviderFailure,
    Refusal,
)
from std.testing import assert_equal, assert_false, assert_true


def main() raises:
    assert_equal(String(TimeError(TimeError.OutOfRange)), "OutOfRange")
    assert_equal(
        String(TimeError(TimeError.SubmillisecondPrecision)),
        "SubmillisecondPrecision",
    )
    var before_epoch = UtcMillis(-250)
    var deadline = Deadline.after(before_epoch, Duration.from_milliseconds(500))
    assert_equal(deadline.instant().value(), Int64(250))
    assert_false(deadline.has_elapsed(before_epoch))
    assert_true(deadline.has_elapsed(UtcMillis(250)))
    assert_false(Bool(deadline.remaining(UtcMillis(251))))
    if case .some(remaining) = deadline.remaining(before_epoch):
        assert_equal(remaining.subsec_nanoseconds(), UInt32(500_000_000))
    else:
        raise Error("deadline should be pending")

    var first = UtcMillis(Int64.min)
    var last = UtcMillis(Int64.max)
    var full_span = Duration.from_milliseconds(UInt64.max)
    assert_equal(first.checked_add(full_span).value(), Int64.max)
    assert_equal(last.checked_sub(full_span).value(), Int64.min)
    if case .some(remaining) = Deadline.at(last).remaining(first):
        assert_true(remaining == full_span)
    else:
        raise Error("full-range deadline should be pending")

    var overflow = 0
    try:
        _ = last.checked_add(Duration.from_milliseconds(1))
    except error:
        overflow = error.code
    assert_equal(overflow, TimeError.OutOfRange)
    var underflow = 0
    try:
        _ = first.checked_sub(Duration.from_milliseconds(1))
    except error:
        underflow = error.code
    assert_equal(underflow, TimeError.OutOfRange)
    var fractional = 0
    try:
        _ = before_epoch.checked_add(Duration.from_nanoseconds(999_999))
    except error:
        fractional = error.code
    assert_equal(fractional, TimeError.SubmillisecondPrecision)

    var sample = UtcMillis.from_system_time(SystemTime(-1, 744_000_000))
    assert_equal(sample.value(), Int64(-256))
    var persisted = Deadline.at(sample)
    var bytes = persisted.instant().to_be_bytes()
    for index in range(7):
        assert_equal(bytes[index], UInt8(255))
    assert_equal(bytes[7], UInt8(0))
    var restored = Deadline.at(UtcMillis.from_be_bytes(bytes))
    assert_equal(restored.instant().value(), sample.value())
    if case .some(remaining) = restored.remaining(UtcMillis(-300)):
        assert_equal(remaining.subsec_nanoseconds(), UInt32(44_000_000))
    else:
        raise Error("native deadline should retain its signed instant")
    var native = restored.instant().to_system_time()
    assert_equal(native.tv_sec, -1)
    assert_equal(native.tv_nsec, 744_000_000)
    assert_equal(
        UtcMillis.from_be_bytes(first.to_be_bytes()).value(), Int64.min
    )
    assert_equal(UtcMillis.from_be_bytes(last.to_be_bytes()).value(), Int64.max)
    print(
        "wall deadlines: exact milliseconds, signed range, typed failures and"
        " stable bytes PASS"
    )
    shared_clock(sample)


@fieldwise_init
struct Environment(HasWallClock):
    comptime WallClockType = TestWallClock
    var frames: PreparedMemory
    var clock: TestWallClock

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def wall_clock(ref self) -> ref[self] TestWallClock:
        return self.clock


def map_memory(error: MemoryError) -> TimeError:
    return TimeError(100 + error.code)


struct Errors(FailurePolicy):
    comptime E = TimeError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> TimeError:
        return TimeError(100 + reason.code)

    def interruption(self) -> TimeError:
        return TimeError(201)

    def provider_failure(self, reason: ProviderFailure) -> TimeError:
        return TimeError(202)

    def defect(self, var reason: Defect) -> TimeError:
        return TimeError(203)

    def finalization(self, var reason: Finalization[TimeError]) -> TimeError:
        return TimeError(204)


def shared_clock(native_instant: UtcMillis) raises:
    var construction = PreparedMemory(2, 512)
    var storage = PreparedMemory(2, 512)
    var caller = TestWallClock(storage, UtcMillis(-150))
    var reading = wall_now[Environment, map_memory](construction)
    var first = Environment(PreparedMemory(5, 512), caller.try_clone())
    var second = Environment(
        PreparedMemory(5, 512), TestWallClock(storage, UtcMillis(70))
    )
    assert_equal(reading.run(first, Errors()).take().value(), Int64(-150))
    assert_equal(
        caller.advance(Duration.from_milliseconds(300)).value(), Int64(150)
    )
    assert_equal(reading.run(first, Errors()).take().value(), Int64(150))
    assert_equal(reading.run(second, Errors()).take().value(), Int64(70))
    caller.set(native_instant)
    assert_equal(caller.instant().value(), native_instant.value())
    assert_equal(
        reading.run(first, Errors()).take().value(), native_instant.value()
    )

    var exhausted = Environment(PreparedMemory(0, 512), caller.try_clone())
    var refusal = 0
    try:
        _ = reading.run(exhausted, Errors()).take()
    except error:
        refusal = error.code
    assert_equal(refusal, 100 + MemoryError.NoSlot)

    caller.set(UtcMillis(Int64.max))
    var overflow = 0
    try:
        _ = caller.advance(Duration.from_milliseconds(1))
    except error:
        overflow = error.code
    assert_equal(overflow, TimeError.OutOfRange)
    assert_equal(reading.run(first, Errors()).take().value(), Int64.max)
    print(
        "wall clock: shared admitted state, R substitution, typed refusal and"
        " failed advance rollback PASS"
    )
