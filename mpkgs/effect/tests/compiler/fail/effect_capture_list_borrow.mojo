from effect import Effect, HasMemory, MemoryError, Outcome, PreparedMemory


@fieldwise_init
struct Env(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def count[
    origin: ImmOrigin
](capture: List[Pointer[Int, origin]], mut env: Env) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(len(capture))


def refusal(error: MemoryError) -> Int:
    return error.code


def main() raises:
    var local = 17
    var pointer = Pointer(to=local).as_imm()
    comptime origin = type_of(pointer).origin
    comptime Capture = List[Pointer[Int, origin]]
    var pointers: Capture = [pointer]
    var storage = PreparedMemory(2, 512)
    # expected-error: stored capture contains a borrowed reference
    _ = Effect[Int, Int, Env].leaf[Capture, count[origin], refusal](
        pointers^, storage
    )
