"""A prepared successor must preserve its predecessor's error role."""
from effect.core.computation import Exit, HasMemory
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.prepared_protocol import Ready
from effect.runtime.prepared_graph import bind_then


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def predecessor(var value: Int, mut environment: Environment) -> Exit[Int, Int]:
    return .success(value)


def successor(
    var value: Int, mut environment: Environment
) -> Exit[Int, String]:
    return .success(value)


comptime Left = Ready[Int, Int, Int, Environment, predecessor]
comptime Next = Ready[Int, Int, String, Environment, successor]


def select(environment: Environment) raises MemoryError -> PreparedMemory:
    return environment.memory().try_clone()


def factory(var capture: Int, var value: Int) -> Next:
    return Next(capture + value)


def on_capacity(error: MemoryError) -> String:
    return "capacity"


def main():
    var left = Left(7)
    # All successor callbacks use Next.Error; Left.Error is the mismatch.
    # expected-error: prepared successor errors must match
    var recipe = bind_then[Left, Next, Int, select, factory, on_capacity](
        left^, 1
    )
    _ = recipe^
