from effect.core.computation import Effect, HasMemory, Exit
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -20

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -30

    def defect(self, var reason: Defect) -> Int:
        return -40

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -50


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


def next_step(
    var value: Int, mut env: Environment
) -> Effect[Int, Int, Environment]:
    return Effect[Int, Int, Environment].leaf[Int, start, refusal](
        value + 1, env.memory()
    )


def main() raises:
    var storage = PreparedMemory(8, 512)
    var recipe = Effect[Int, Int, Environment].leaf[Int, start, refusal](
        1, storage
    )

    var program = recipe^.bind[Int, next_step, refusal](storage)
    var env = Environment(PreparedMemory(8, 512))
    print(program.run(env, Policy()).take())
