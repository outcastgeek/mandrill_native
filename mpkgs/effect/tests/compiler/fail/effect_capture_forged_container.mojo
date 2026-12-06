from effect import Effect, HasMemory, MemoryError, Outcome, PreparedMemory
from effect.core.capture import _ArrayShape, _VariantShape
from std.builtin.variadics import _MLIR


@fieldwise_init
struct Env(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct Forged[origin: ImmOrigin](_ArrayShape, _VariantShape):
    comptime _cabi_element_type = Int
    comptime _cabi_length = 1
    var pointer: Pointer[Int, Self.origin]

    @staticmethod
    def _capture_case_types() -> _MLIR.KGENParamListType[AnyType]:
        return Tuple[Int, UInt].__element_types


def read[
    origin: ImmOrigin
](capture: Forged[origin], mut env: Env) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(capture.pointer[])


def refusal(error: MemoryError) -> Int:
    return error.code


def main() raises:
    var local = 42
    var pointer = Pointer(to=local).as_imm()
    var capture = Forged(pointer)
    comptime origin = type_of(pointer).origin
    var storage = PreparedMemory(8, 2048)
    # expected-error: stored capture contains a borrowed reference
    _ = Effect[Int, Int, Env].leaf[Forged[origin], read[origin], refusal](
        capture^, storage
    )
