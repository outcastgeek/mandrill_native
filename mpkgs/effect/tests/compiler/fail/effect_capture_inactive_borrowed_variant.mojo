from effect import Effect, HasMemory, MemoryError, Outcome, PreparedMemory
from std.utils import Variant


@fieldwise_init
struct Env(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


comptime Choice[origin: ImmOrigin] = Variant[Int, Pointer[Int, origin]]


def read[
    origin: ImmOrigin
](capture: Array[Choice[origin], 1], mut env: Env) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(42)


def refusal(error: MemoryError) -> Int:
    return error.code


def main() raises:
    var local = 17
    var pointer = Pointer(to=local).as_imm()
    comptime origin = type_of(pointer).origin
    comptime Capture = Array[Choice[origin], 1]
    var owned_arm: Capture = [Choice[origin](42)]
    var storage = PreparedMemory(8, 2048)
    # expected-error: stored capture contains a borrowed reference
    _ = Effect[Int, Int, Env].leaf[Capture, read[origin], refusal](
        owned_arm^, storage
    )
