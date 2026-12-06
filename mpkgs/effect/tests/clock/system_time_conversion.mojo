"""Exact native timestamp conversion, stable bytes and deadline arithmetic."""
from std.testing import assert_equal, assert_false, assert_true
from effect import Deadline, Duration, SystemTime, UtcMillis


def check(seconds: Int, nanoseconds: Int, milliseconds: Int64) raises:
    var native = SystemTime(seconds, nanoseconds)
    var instant = UtcMillis.from_system_time(native)
    assert_equal(instant.value(), milliseconds)
    var restored = instant.to_system_time()
    assert_equal(restored.tv_sec, seconds)
    assert_equal(restored.tv_nsec, nanoseconds)
    assert_true(restored.tv_nsec >= 0 and restored.tv_nsec < 1_000_000_000)
    var encoded = instant.to_be_bytes()
    var decoded = UtcMillis.from_be_bytes(encoded)
    assert_true(decoded == instant)
    var from_bytes = decoded.to_system_time()
    assert_equal(from_bytes.tv_sec, seconds)
    assert_equal(from_bytes.tv_nsec, nanoseconds)


def stable_bytes() raises:
    var minus_one = UtcMillis.from_system_time(SystemTime(-1, 999_000_000))
    var negative_bytes = minus_one.to_be_bytes()
    for index in range(8):
        assert_equal(negative_bytes[index], UInt8(255))
    var positive = UtcMillis.from_system_time(SystemTime(0, 256_000_000))
    var positive_bytes = positive.to_be_bytes()
    for index in range(6):
        assert_equal(positive_bytes[index], UInt8(0))
    assert_equal(positive_bytes[6], UInt8(1))
    assert_equal(positive_bytes[7], UInt8(0))
    var first = UtcMillis(Int64.min).to_be_bytes()
    var last = UtcMillis(Int64.max).to_be_bytes()
    assert_equal(first[0], UInt8(128))
    assert_equal(last[0], UInt8(127))
    for index in range(1, 8):
        assert_equal(first[index], UInt8(0))
        assert_equal(last[index], UInt8(255))


def deadlines() raises:
    var before = UtcMillis.from_system_time(SystemTime(-1, 750_000_000))
    var after = UtcMillis.from_system_time(SystemTime(0, 250_000_000))
    var half_second = Duration.from_milliseconds(500)
    var deadline = Deadline.after(before, half_second)
    assert_true(deadline.instant() == after)
    var native = deadline.instant().to_system_time()
    assert_equal(native.tv_sec, 0)
    assert_equal(native.tv_nsec, 250_000_000)
    assert_false(deadline.has_elapsed(before))
    assert_true(deadline.has_elapsed(after))
    guard case .some(remaining) = deadline.remaining(before) else:
        raise Error("expected exact remaining duration")
    assert_true(remaining == half_second)
    assert_true(after.checked_sub(half_second) == before)
    assert_true(
        before.checked_add(Duration.from_milliseconds(250)) == UtcMillis(0)
    )

    var first = UtcMillis.from_system_time(
        SystemTime(-9_223_372_036_854_776, 192_000_000)
    )
    var last = UtcMillis.from_system_time(
        SystemTime(9_223_372_036_854_775, 807_000_000)
    )
    var full = Duration.from_milliseconds(UInt64.max)
    assert_true(first.checked_add(full) == last)
    assert_true(last.checked_sub(full) == first)
    guard case .some(full_remaining) = Deadline.at(last).remaining(first) else:
        raise Error("expected full-range remaining duration")
    assert_true(full_remaining == full)


def main() raises:
    check(0, 0, 0)
    check(0, 1_000_000, 1)
    check(1, 0, 1_000)
    check(1, 250_000_000, 1_250)
    check(42, 999_000_000, 42_999)
    check(-1, 750_000_000, -250)
    check(-1, 999_000_000, -1)
    check(-1, 0, -1_000)
    check(-2, 999_000_000, -1_001)
    check(-2, 1_000_000, -1_999)
    check(-123, 456_000_000, -122_544)
    check(59, 999_000_000, 59_999)
    check(-60, 1_000_000, -59_999)
    check(-9_223_372_036_854_776, 192_000_000, Int64.min)
    check(-9_223_372_036_854_776, 193_000_000, Int64.min + 1)
    check(9_223_372_036_854_775, 806_000_000, Int64.max - 1)
    check(9_223_372_036_854_775, 807_000_000, Int64.max)
    stable_bytes()
    deadlines()
