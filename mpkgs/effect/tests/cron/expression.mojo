from effect.time.cron import Cron, CronParseError, CivilDateTime
from std.testing import assert_true, assert_false, assert_equal


def main() raises:
    var recipe = Cron.parse("*/15 9-17 * * 1-5")
    assert_true(recipe.matches(CivilDateTime(2026, 12, 7, 9, 15, 0)))
    assert_false(recipe.matches(CivilDateTime(2026, 12, 7, 9, 16, 0)))
    assert_false(recipe.matches(CivilDateTime(2026, 12, 6, 9, 15, 0)))
    var sunday = Cron.parse("0 0 0 * * 7")
    assert_true(sunday.matches(CivilDateTime(2026, 12, 6, 0, 0, 0)))
    var either = Cron[0].parse("0 0 0 7 * 0")
    var both = Cron[1].parse("0 0 0 7 * 0")
    var monday = CivilDateTime(2026, 12, 7, 0, 0, 0)
    assert_true(either.matches(monday))
    assert_false(both.matches(monday))
    var unicode = Cron.parse("0\u00a00\u20030 * * +0")
    assert_true(unicode.matches(CivilDateTime(2026, 12, 6, 0, 0, 0)))
    var failed = 0
    try:
        _ = Cron.parse("* * * * */0")
    except error:
        failed = error.kind
    assert_equal(failed, CronParseError.InvalidStep)
    failed = 0
    try:
        _ = Cron.parse("* * * * 8")
    except error:
        failed = error.kind
    assert_equal(failed, CronParseError.InvalidRange)
