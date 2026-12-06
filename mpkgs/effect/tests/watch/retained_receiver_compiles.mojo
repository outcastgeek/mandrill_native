from std.testing import assert_true
from effect.core.computation import Effect, HasMemory
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)
from effect.concurrent.watch import prepared_watch


@fieldwise_init
struct Env(HasMemory):
    var backing: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


struct Policy(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return -1

    def interruption(self) -> Int:
        return -2

    def defect(self, var reason: Defect) -> Int:
        return -3

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -4

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -5


def refusal(error: MemoryError) -> Int:
    return -1


def inspect[
    C: Movable & Deinitable
](capture: C, mut env: Env) -> Outcome[NoneType, Int]:
    return Outcome[NoneType, Int].success(None)


def make_recipe(
    mut construction: PreparedMemory,
) raises -> Effect[NoneType, Int, Env]:
    var control = PreparedMemory(1, 1024)
    var listeners = PreparedMemory(1, 128)
    var versions = PreparedMemory(2, 128)
    var prepared = prepared_watch(control, listeners, versions, 1)
    try:
        var sender, receiver = prepared^.take()
        var capture = receiver^
        return Effect[NoneType, Int, Env].leaf[
            type_of(capture), inspect[type_of(capture)], refusal
        ](capture^, construction)
    except error:
        raise Error("unexpected preparation refusal")


def main() raises:
    var construction = PreparedMemory(4, 1024)
    var recipe = make_recipe(construction)
    var environment = Env(PreparedMemory(8, 1024))
    var result = recipe.run(environment, Policy())
    assert_true(result.is_success())
    _ = result^.take()
