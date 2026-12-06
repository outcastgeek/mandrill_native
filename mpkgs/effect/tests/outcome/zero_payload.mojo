from effect.core.outcome import Outcome
from effect.core.outcome import (
    FailurePolicy,
    Finalization,
    Refusal,
    Defect,
    ProviderFailure,
)
from effect.core.computation import Effect, HasMemory
from effect.memory import PreparedMemory, MemoryError
from std.testing import assert_equal


def observe(var result: Outcome[NoneType, NoneType]) -> Bool:
    try:
        _ = result^.take()
        return True
    except error:
        _ = error
        return False


def main() raises:
    var success = Outcome[NoneType, NoneType].success(None)
    var failure = Outcome[NoneType, NoneType].failure(None)
    assert_equal(success.is_success(), True)
    assert_equal(failure.is_failure(), True)
    assert_equal(observe(success^), True)
    assert_equal(observe(failure^), False)
    test_unit_error_runtime()
    print("zero payload outcome passed")


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory
    var calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


@fieldwise_init
struct UnitPolicy(FailurePolicy):
    comptime E = NoneType

    def refusal(self, var reason: Refusal) -> NoneType:
        return None

    def interruption(self) -> NoneType:
        return None

    def provider_failure(self, reason: ProviderFailure) -> NoneType:
        return None

    def defect(self, var reason: Defect) -> NoneType:
        return None

    def finalization(self, var reason: Finalization[NoneType]) -> NoneType:
        return None


def unit_memory(reason: MemoryError) -> NoneType:
    return None


def failed_unit(capture: Int, mut env: Environment) -> Outcome[Int, NoneType]:
    env.calls += 1
    return Outcome[Int, NoneType].failure(None)


def recover_unit(var error: NoneType) -> Outcome[Int, NoneType]:
    return Outcome[Int, NoneType].success(99)


def test_unit_error_runtime() raises:
    var construction = PreparedMemory(8, 1024)
    var source = Effect[Int, NoneType, Environment].leaf[
        Int, failed_unit, unit_memory
    ](0, construction)
    var recipe = source^.recover[recover_unit, unit_memory](construction)
    var env = Environment(PreparedMemory(8, 1024), 0)
    var recovered = recipe.run(env, UnitPolicy())
    assert_equal(recovered.is_success(), True)
    assert_equal(recovered^.take(), 99)
    assert_equal(env.calls, 1)
    assert_equal(env.frames.usage().active, 0)

    var empty = Environment(PreparedMemory(0, 1024), 0)
    var refused = recipe.run(empty, UnitPolicy())
    assert_equal(refused.is_failure(), True)
    var caught = False
    try:
        _ = refused^.take()
    except error:
        _ = error
        caught = True
    assert_equal(caught, True)
    assert_equal(empty.calls, 0)
    assert_equal(empty.frames.usage().active, 0)
