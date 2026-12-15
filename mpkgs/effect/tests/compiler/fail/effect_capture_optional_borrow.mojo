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
    origin: ImmOrigin
](value: Optional[Pointer[Int, origin]], mut env: Env) -> Outcome[Int, Int]:
    if case .some(pointer) = value:
        return Outcome[Int, Int].success(pointer[])
    return Outcome[Int, Int].failure(-1)


def make(mut storage: PreparedMemory) -> Effect[Int, Int, Env]:
    var value = 17
    var pointer = Pointer(to=value).as_imm()
    var wrapped: Optional[type_of(pointer)] = pointer
    comptime Capture = Optional[type_of(pointer)]
    comptime apply = read[origin_of(pointer[])]
    # expected-error: stored capture contains a borrowed reference
    return Effect[Int, Int, Env].leaf[Capture, apply, refusal](
        wrapped^, storage
    )


def main() raises:
    var storage = PreparedMemory(2, 512)
    var recipe = make(storage)
    _ = recipe^
