from effect.workflow.durable import DurableContext
from effect.core.computation import Effect, HasMemory
from effect.memory.storage import PreparedMemory


@fieldwise_init
struct Environment(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def forbidden(
    context: DurableContext[Int, Environment],
    var program: Effect[Int, Int, Environment],
):
    # expected-error: value passed to 'program' cannot be converted from 'Effect[Int, Int, Environment]' to 'Durable[A, Int, Environment]', it depends on an unresolved parameter 'A'
    _ = context.bind(program^)


def main():
    pass
