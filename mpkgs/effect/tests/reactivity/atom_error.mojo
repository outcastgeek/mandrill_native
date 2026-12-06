"""Owned evaluator-error extraction does not require Copyable."""
from std.testing import assert_equal
from effect.reactivity.atom.errors import AtomError


@fieldwise_init
struct ErrorValue(Movable):
    var number: Int


def main() raises:
    comptime assert not conforms_to(ErrorValue, Copyable)
    var selected = AtomError[ErrorValue].evaluation(ErrorValue(7))
    var original: ErrorValue
    try:
        original = selected^.into_evaluation()
    except:
        raise Error("unexpected AtomError role")
    assert_equal(original.number, 7)
