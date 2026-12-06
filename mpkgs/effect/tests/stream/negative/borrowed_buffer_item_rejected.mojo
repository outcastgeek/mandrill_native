"""Borrowed capture inside Stream from_iterable must be rejected at compile time."""
from effect import (
    EffectConstruction,
    HasMemory,
    PreparedMemory,
    MemoryError,
    Stream,
    OwnedStreamIterator,
    from_iterable,
)


@fieldwise_init
struct Env(HasMemory):
    var mem: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


def mem_err(error: MemoryError) -> Int:
    return error.code


@fieldwise_init
struct BorrowedCapture[origin: MutOrigin](Movable):
    var ptr: Pointer[Int, Self.origin]


@fieldwise_init
struct OneIter(OwnedStreamIterator):
    comptime Item = Int
    var done: Bool

    def next(mut self) -> Optional[Int]:
        if self.done:
            return None
        self.done = True
        return 1


def make_borrowed[
    origin: MutOrigin
](capture: BorrowedCapture[origin]) -> OneIter:
    return OneIter(False)


# The compiler reports this comptime capture instantiation failure on main.
# expected-error: stored capture contains a borrowed reference
def main() raises:
    var local = 9
    var mem = PreparedMemory(16, 4096)
    var construction = EffectConstruction[Int, Env](mem.try_clone(), mem_err)
    comptime Cap = BorrowedCapture[origin_of(local)]
    comptime Make = make_borrowed[origin_of(local)]
    _ = from_iterable[OneIter, Cap, Int, Env, Make](
        construction, Cap(Pointer(to=local))
    )
