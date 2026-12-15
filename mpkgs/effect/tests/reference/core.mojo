from effect.concurrent.reference import AtomicRef, ReferenceRefusal
from effect.memory.storage import PreparedMemory
from std.testing import assert_equal


@fieldwise_init
struct State(Movable):
    var number: Int


def inspect(value: State) -> Int:
    return value.number


def update(value: State) -> Tuple[Int, State]:
    return (value.number, State(value.number + 1))


def mutate(mut value: State) -> Int:
    value.number += 2
    return value.number


def main() raises:
    var memory = PreparedMemory(1, 512)
    var admitted = AtomicRef[State].prepare(memory, State(17))
    var reference: AtomicRef[State]
    try:
        reference = admitted^.take()
    except error:
        raise Error("unexpected physical refusal")
    var alias = reference.try_clone()
    assert_equal(reference.with_now(inspect), 17)
    assert_equal(alias.modify_now(update), 17)
    assert_equal(reference.with_now(inspect), 18)
    assert_equal(reference.modify_in_place_now(mutate), 20)
    var previous = reference.replace_now(State(31))
    assert_equal(previous.number, 20)
    assert_equal(alias.with_now(inspect), 31)
    assert_equal(memory.usage().active, 1)
    assert_equal(reference.with_now(inspect), 31)
    print(
        "Reference: shared move-only cell, inspect, atomic modify, in-place"
        " mutate, replace"
    )
