from effect.core.computation import Effect, HasMemory
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import Outcome


@fieldwise_init
struct Environment(HasMemory):
    var backing: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


@fieldwise_init
struct Other(HasMemory):
    var backing: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


def start(value: Int, mut env: Environment) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(value)


def refusal(error: MemoryError) -> Int:
    return -error.code


def string_refusal(error: MemoryError) -> String:
    return String(error.code)


def next_step(
    var value: Int, mut env: Environment
) -> Effect[Int, String, Environment]:
    return Effect[Int, String, Environment](string_refusal)


def main() raises:
    var storage = PreparedMemory(8, 512)
    var recipe = Effect[Int, Int, Environment].leaf[Int, start, refusal](
        1, storage
    )
    # expected-error: parameter 'next' has 'def(var Int, mut Environment) thin -> Effect[Int, Int, Environment]' type, but value has type 'def next_step(var value: Int, mut env: Environment) thin -> Effect[Int, String, Environment]'
    var program = recipe^.bind[Int, next_step, refusal](storage)
    _ = program^
