from effect import Outcome
from std.testing import assert_equal


@fieldwise_init
struct Receipt(Movable):
    var amount: Int


@fieldwise_init
struct Refused(Movable):
    var requested: Int
    var available: Int


def inspect(var result: Outcome[Receipt, Refused]) -> Int:
    try:
        var receipt = result^.take()
        return receipt.amount
    except refusal:
        return refusal.available - refusal.requested


def main() raises:
    assert_equal(inspect(Outcome[Receipt, Refused].success(Receipt(42))), 42)
    assert_equal(inspect(Outcome[Receipt, Refused].failure(Refused(10, 3))), -7)
