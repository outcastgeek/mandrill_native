from effect.transactional import TransactionContext
from effect.core.computation import Effect, HasMemory
from effect.memory.storage import PreparedMemory


@fieldwise_init
struct Environment(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def forbidden[
    origin: MutOrigin
](
    mut context: TransactionContext[Int, origin],
    program: Effect[Int, Int, Environment],
):
    # expected-error: value passed to 'program' cannot be converted from 'Effect[Int, Int, Environment]' to 'Transaction[A, Int]', it depends on an unresolved parameter 'A'
    _ = context.bind(program)


def main():
    pass
