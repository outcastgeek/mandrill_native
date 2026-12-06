"""An inline refusal rejects checked cloning while zip preserves lazy custody."""
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError
from std.testing import assert_equal, assert_true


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
struct Env(HasMemory):
    var backing: PreparedMemory
    var calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


def original_mapper(error: MemoryError) -> Int:
    return -700 - error.code


def composition_mapper(error: MemoryError) -> Int:
    return -800 - error.code


def left(value: Int, mut env: Env) -> Outcome[Int, Int]:
    env.calls += 1
    return Outcome[Int, Int].success(value)


def main() raises:
    var storage = PreparedMemory(32, 4096)
    var env = Env(PreparedMemory(16, 4096), 0)
    var original_error = MemoryError(MemoryError.NoSlot, 17, 3)
    var source = Effect[Int, Int, Env].refused(
        original_error.copy(), original_mapper
    )
    var before = storage.usage().attempts
    var rejected = False
    try:
        var unexpected = source.try_clone_recipe(storage)
    except error:
        rejected = True
        assert_equal(error.code, original_error.code)
        assert_equal(error.requested, original_error.requested)
        assert_equal(error.available, original_error.available)
    assert_true(rejected)
    assert_equal(storage.usage().attempts, before)
    guard case .some(ref error) = source.construction_error() else:
        raise Error("checked cloning consumed the source refusal")
    assert_equal(error.code, original_error.code)
    var code = 0
    try:
        _ = source.run(env, Policy()).take()
    except error:
        code = error
    assert_equal(code, -700 - original_error.code)

    var success = Effect[Int, Int, Env].leaf[Int, left, composition_mapper](
        42, storage
    )
    var zipped = success^.zip[Int, composition_mapper](source^, storage)
    assert_equal(env.calls, 0)
    assert_equal(Bool(zipped.construction_error()), False)
    for _ in range(2):
        try:
            _ = zipped.run(env, Policy()).take()
        except error:
            code = error
        assert_equal(code, -700 - original_error.code)
    assert_equal(env.calls, 2)
    _ = zipped^
    assert_equal(storage.usage().active, 0)
    assert_equal(env.backing.usage().active, 0)
