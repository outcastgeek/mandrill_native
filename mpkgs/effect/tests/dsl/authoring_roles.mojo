"""Named raising authors and thin Plan callbacks compose with inferred roles."""
from std.testing import assert_equal
from effect.core.dsl import RaisingLeaf, leaf
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.core.computation import HasMemory
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotLease,
)
from effect.authoring.concurrent import all
from effect.authoring.resources import ensuring
from effect.authoring.execution import run


@fieldwise_init
struct Calls(Movable):
    var body: Int
    var cleanup: Int


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory
    var calls: SharedSlot[Calls]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct Read(RaisingLeaf):
    comptime A = Int
    comptime E = Int
    comptime R = Environment
    var payload: SlotLease[Int]

    def apply(self, mut env: Environment) raises Int -> Int:
        env.calls._unsafe_mut_pointer()[].body += 1
        return self.payload.value()


@fieldwise_init
struct Cleanup(RaisingLeaf):
    comptime A = NoneType
    comptime E = Int
    comptime R = Environment

    def apply(self, mut env: Environment) raises Int -> NoneType:
        env.calls._unsafe_mut_pointer()[].cleanup += 1
        return None


def capacity(error: MemoryError) -> Int:
    return -error.code


def named(var value: Int, mut env: Environment) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(value + 1)


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var error: Refusal) -> Int:
        return -error.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, error: ProviderFailure) -> Int:
        return -error.code

    def defect(self, var error: Defect) -> Int:
        return -error.code

    def finalization(self, var error: Finalization[Int]) -> Int:
        return -2


def main() raises:
    comptime assert not conforms_to(
        Read, Copyable
    ), "author capture must be affine"
    var memory = PreparedMemory(128, 8192)
    var calls = memory.reserve[Calls]().initialize(Calls(0, 0)).share()
    var env = Environment(memory.try_clone(), calls.try_clone())
    comptime description = leaf[Read]().bind[next_step=named]().bind[
        next_step=lambda (var value: Int, mut env: Environment) -> Outcome[
            Int, Int
        ]: Outcome[Int, Int].success(value * 2)
    ]()
    var once = description.bind_input_once[capacity](
        Read(memory.reserve[Int]().initialize(8)), memory
    )
    var reusable = Read(memory.reserve[Int]().initialize(9)).effect[capacity](
        memory
    )
    var recipes = [once^, reusable^]
    var batch = all[on_memory=capacity](recipes^, memory)
    var cleanup = Cleanup().effect[capacity](memory)
    var protected = ensuring[on_memory=capacity](batch^, cleanup^, memory)
    assert_equal(calls.value().body, 0)
    assert_equal(calls.value().cleanup, 0)
    var result = run(protected, env, Errors())
    try:
        var values = result^.take()
        assert_equal(values[0], 18)
        assert_equal(values[1], 9)
    except:
        raise Error("expected inferred authoring result")
    assert_equal(calls.value().body, 2)
    assert_equal(calls.value().cleanup, 1)
