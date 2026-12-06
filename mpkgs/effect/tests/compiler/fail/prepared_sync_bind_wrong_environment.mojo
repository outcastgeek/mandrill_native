"""The prepared predecessor's environment must match the public Effect role."""
from effect.core.computation import Effect, Exit, HasMemory
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.prepared_protocol import Ready


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct Other(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def predecessor(var value: Int, mut environment: Environment) -> Exit[Int, Int]:
    return .success(value)


def select(environment: Environment) raises MemoryError -> PreparedMemory:
    return environment.memory().try_clone()


def factory(var capture: Int, var value: Int) -> Int:
    return capture + value


def invoke(value: Int, mut environment: Environment) -> Outcome[Int, Int]:
    return .success(value)


def on_capacity(error: MemoryError) -> Int:
    return error.code


comptime Left = Ready[Int, Int, Int, Environment, predecessor]


def main():
    var left = Left(7)
    # Every callback genuinely uses Left.Environment. The public target differs.
    # expected-error: prepared sync bind environment must equal Effect R
    var recipe = Effect[Int, Int, Other].bind_prepared_sync[
        Left, Int, Int, select, factory, invoke, on_capacity
    ](left^, 1)
    _ = recipe^
