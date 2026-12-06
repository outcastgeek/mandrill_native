from effect import (
    BorrowedEnvironment,
    BorrowedPendingOperation,
    Effect,
    FailureReason,
    HasMemory,
    MemoryError,
    Outcome,
    PreparedMemory,
    borrowed_pending,
)
from effect.runtime.poll import RunContext


@fieldwise_init
struct Environment[origin: ImmOrigin](HasMemory):
    var storage: PreparedMemory
    var source: Pointer[Int, Self.origin]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct RetainsPointer[origin: ImmOrigin](BorrowedPendingOperation):
    comptime Input = Int
    comptime A = Int
    comptime E = Int
    var source: Pointer[Int, Self.origin]

    def poll(
        mut self, input: Int, mut context: RunContext
    ) -> Optional[Outcome[Int, FailureReason[Int]]]:
        return Outcome[Int, FailureReason[Int]].success(self.source[] + input)


def factory[
    origin: ImmOrigin
](input: Int, mut env: Environment[origin]) -> RetainsPointer[origin]:
    return RetainsPointer(env.source)


def use[
    base: ImmOrigin, borrow: ImmOrigin
](
    var recipe: Effect[
        Int, Int, BorrowedEnvironment[Int, Environment[base], borrow]
    ],
    var env: BorrowedEnvironment[Int, Environment[base], borrow],
) -> Int:
    return 0


def refusal(error: MemoryError) -> Int:
    return error.code


def main() raises:
    var source = 17
    var selected = 25
    var pointer = Pointer(to=source).as_imm()
    comptime base_origin = type_of(pointer).origin
    var storage = PreparedMemory(8, 2048)
    # expected-error: stored capture contains a borrowed reference
    _ = borrowed_pending[
        RetainsPointer[base_origin],
        factory=factory[base_origin],
        on_memory=refusal,
        use=use[base_origin, _],
    ](
        selected,
        Environment(storage.try_clone(), pointer),
        storage,
    )
