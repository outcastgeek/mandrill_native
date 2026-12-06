"""Runner inference and concrete composed-description execution geometry."""
from std.testing import assert_equal, assert_true
from effect.authoring.execution import (
    run,
    run_with_frames,
    run_prepared,
    prepared_execution_layout,
    prepared_recipe_layout,
    prepared_recipe_slots,
)
from effect.core.computation import Effect, EffectConstruction, HasMemory, Exit
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError
from effect.memory.frames import RunFrames
from effect.runtime.prepared_protocol import Ready, Then
from effect.runtime.prepared_graph import ready, then


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory
    var calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


struct Policy(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var error: Refusal) -> Int:
        return -error.code

    def interruption(self) -> Int:
        return -20

    def provider_failure(self, error: ProviderFailure) -> Int:
        return -30

    def defect(self, var error: Defect) -> Int:
        return -40

    def finalization(self, var error: Finalization[Int]) -> Int:
        return -50


def on_memory(error: MemoryError) -> Int:
    return -error.code


def ordinary(value: Int) -> Int:
    return value + 1


def initial(var value: Int, mut env: Environment) -> Exit[Int, Int]:
    env.calls += 1
    return Exit[Int, Int].success(value)


def double(var value: Int, mut env: Environment) -> Exit[Int, Int]:
    env.calls += 1
    return Exit[Int, Int].success(value * 2)


comptime First = Ready[Int, Int, Int, Environment, initial]
comptime Next = Ready[Int, Int, Int, Environment, double]


def successor(var capture: NoneType, var value: Int) -> Next:
    return ready[Int, Int, Int, Environment, double](value)


comptime Program = Then[First, Next, NoneType, successor]


def description(value: Int) -> Program:
    var first = ready[Int, Int, Int, Environment, initial](value)
    return then[First, Next, NoneType, successor](first^, None)


def main() raises:
    var program = description(21)
    var recipe_geometry = prepared_recipe_layout(program).maximum(
        Effect[Int, Int, Environment].sync_recipe_layout[Int]()
    )
    var slots = (
        prepared_recipe_slots()
        + Effect[Int, Int, Environment].sync_recipe_slots()
    )
    var construction = EffectConstruction[Int, Environment](
        PreparedMemory(
            slots, recipe_geometry.size(), max(64, recipe_geometry.alignment())
        ),
        on_memory,
    )
    var env = Environment(PreparedMemory(16, 4096), 0)
    var frames = RunFrames(env.frames.try_clone(), PreparedMemory(16, 4096))
    var recipe = Effect[Int, Int, Environment].sync_with_storage[Int, ordinary](
        construction, 20
    )
    assert_equal(run(recipe, env, Policy()).take(), 21)
    assert_equal(run_with_frames(recipe, env, frames, Policy()).take(), 21)
    var geometry = prepared_execution_layout(program)
    var canonical = Effect[
        Int, Int, Environment
    ].prepared_graph_execution_layout[Program]()
    assert_equal(geometry.size(), canonical.size())
    assert_equal(geometry.alignment(), canonical.alignment())
    assert_true(geometry.size() > 0)
    assert_equal(env.calls, 0)
    var result = run_prepared(program^, construction, env, frames, Policy())
    assert_equal(result^.take(), 42)
    assert_equal(env.calls, 2)
