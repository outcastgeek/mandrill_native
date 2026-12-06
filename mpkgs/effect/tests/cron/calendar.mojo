from effect.time.cron import CivilDateTime, FixedOffsetZone, CalendarTimeError
from std.testing import assert_equal, assert_true


def main() raises:
    var epoch = CivilDateTime(1970, 1, 1, 0, 0, 0)
    assert_equal(epoch.epoch_seconds(), 0)
    assert_equal(epoch.weekday(), 4)
    var before = CivilDateTime.from_epoch_seconds(-1)
    assert_equal(before.components(), (1969, 12, 31, 23, 59, 59))
    assert_true(before < epoch)
    assert_true(before <= epoch)
    assert_true(epoch > before)
    assert_true(epoch >= before)
    assert_true(CivilDateTime.new(1970, 1, 1, 0, 0, 0) == epoch)
    var years: Array[Int, 9] = [
        -262143,
        -400,
        -1,
        0,
        1,
        1900,
        2000,
        2026,
        262142,
    ]
    for year in years:
        var civil = CivilDateTime(year, 3, 1, 12, 34, 56)
        assert_equal(
            CivilDateTime.from_epoch_seconds(
                civil.epoch_seconds()
            ).components(),
            civil.components(),
        )
    assert_equal(CivilDateTime(2000, 2, 29, 0, 0, 0).weekday(), 2)
    var invalid = False
    try:
        _ = CivilDateTime(1900, 2, 29, 0, 0, 0)
    except error:
        invalid = error.code == CalendarTimeError.InvalidLocalDateTime
    assert_true(invalid)
    var zone = FixedOffsetZone.east_seconds(3600)
    assert_equal(zone.resolve(epoch).earlier.value(), -3600000)
    invalid = False
    try:
        _ = zone.resolve(CivilDateTime(-262143, 1, 1, 0, 0, 0))
    except error:
        invalid = error.code == CalendarTimeError.OutOfRange
    assert_true(invalid)
