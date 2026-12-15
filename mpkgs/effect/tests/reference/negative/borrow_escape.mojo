from effect.concurrent.reference import AtomicRef
from effect.memory.storage import PreparedMemory


@fieldwise_init
struct State(Movable):
    var number: Int


def borrow(ref value: State) -> ref[value] Int:
    return value.number


def inspect(value: State) -> Int:
    return value.number


def main() raises:
    var memory = PreparedMemory(1, 512)
    var admitted = AtomicRef[State].prepare(memory, State(17))
    var reference: AtomicRef[State]
    try:
        reference = admitted^.take()
    except error:
        raise Error("unexpected refusal")
    # expected-error: cannot be converted from 'def borrow(ref[_] value: State) thin -> ref[_] Int' to 'Inspect'
    var leaked = reference.with_now(borrow)
    print(leaked)
