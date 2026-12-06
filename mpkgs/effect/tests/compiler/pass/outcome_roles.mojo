from effect import Outcome
from std.testing import assert_equal


def increment(var value: Int) -> Int:
    return value + 1


def main() raises:
    var value = Outcome[Int, Int].success(7)
    var mapped = value^.map[Int](increment)
    assert_equal(mapped^.take(), 8)
