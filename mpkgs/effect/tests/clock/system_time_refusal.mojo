"""Exact native time refusals preserve numeric inputs and signed UTC bytes."""
from std.testing import assert_equal
from effect import SystemTime, TimeError, UtcMillis


def refused(seconds: Int, nanos: Int, expected: Int) raises:
    var source = SystemTime(seconds, nanos)
    var code = 0
    try:
        _ = UtcMillis.from_system_time(source)
    except error:
        code = error.code
    assert_equal(code, expected)
    assert_equal(source.tv_sec, seconds)
    assert_equal(source.tv_nsec, nanos)


def exact_extreme(value: Int64, seconds: Int, nanos: Int) raises:
    var instant = UtcMillis(value)
    var source = SystemTime(seconds, nanos)
    var converted = UtcMillis.from_system_time(source)
    assert_equal(converted.value(), value)
    assert_equal(source.tv_sec, seconds)
    assert_equal(source.tv_nsec, nanos)
    var native = instant.to_system_time()
    assert_equal(native.tv_sec, seconds)
    assert_equal(native.tv_nsec, nanos)
    assert_equal(UtcMillis.from_system_time(native).value(), value)
    var encoded = instant.to_be_bytes()
    var converted_bytes = converted.to_be_bytes()
    assert_equal(encoded[0], UInt8(128 if value < 0 else 127))
    for index in range(1, 8):
        assert_equal(encoded[index], UInt8(0 if value < 0 else 255))
    for index in range(8):
        assert_equal(converted_bytes[index], encoded[index])
    assert_equal(UtcMillis.from_be_bytes(encoded).value(), value)


def main() raises:
    # Normalized +1.000001ms and -1.000001ms must never silently round.
    refused(0, 1_000_001, TimeError.SubmillisecondPrecision)
    refused(-1, 998_999_999, TimeError.SubmillisecondPrecision)
    refused(0, -1, TimeError.OutOfRange)
    refused(0, 1_000_000_000, TimeError.OutOfRange)
    refused(Int.min, 0, TimeError.OutOfRange)
    refused(Int.max, 0, TimeError.OutOfRange)
    # Adjacent exact milliseconds lie outside the signed UTC representation.
    refused(-9_223_372_036_854_776, 191_000_000, TimeError.OutOfRange)
    refused(9_223_372_036_854_775, 808_000_000, TimeError.OutOfRange)
    exact_extreme(Int64.min, -9_223_372_036_854_776, 192_000_000)
    exact_extreme(Int64.max, 9_223_372_036_854_775, 807_000_000)
