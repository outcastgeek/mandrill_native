"""Compile rejection: an escaping leaf cannot retain a local borrowed pointer."""

from effect.core.computation import Effect, HasMemory
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import Outcome


@fieldwise_init
struct Env(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def refusal(error: MemoryError) -> Int:
    return -error.code


def read[
    origin: MutOrigin
](value: Pointer[Int, origin], mut env: Env) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(value[])


def make(mut storage: PreparedMemory) -> Effect[Int, Int, Env]:
    var value = 17
    var pointer = Pointer(to=value)
    # expected-error: stored capture contains a borrowed reference or opaque field
    return Effect[Int, Int, Env].leaf[
        Pointer[Int, origin_of(value)], read[origin_of(value)], refusal
    ](pointer, storage)


def main() raises:
    var storage = PreparedMemory(2, 512)
    var recipe = make(storage)
    _ = recipe^
