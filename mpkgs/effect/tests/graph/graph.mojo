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
    var factories: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


@fieldwise_init
struct Capture(Movable):
    var value: Int
    var drops: Pointer[Int, MutUnsafeUntrackedOrigin]

    def __deinit__(deinit self):
        self.drops[] += 1


def captured(value: Capture, mut env: Env) -> Outcome[Int, Int]:
    env.calls += 1
    return Outcome[Int, Int].success(value.value)


def leaf(value: Int, mut env: Env) -> Outcome[Int, Int]:
    env.calls += 1
    return Outcome[Int, Int].success(value)


def failing(value: Int, mut env: Env) -> Outcome[Int, Int]:
    env.calls += 1
    return Outcome[Int, Int].failure(value)


def increment(var value: Int) -> Int:
    return value + 1


def refusal(error: MemoryError) -> Int:
    return -error.code


def continuation(var value: Int, mut env: Env) -> Effect[Int, Int, Env]:
    env.factories += 1
    return Effect[Int, Int, Env].leaf[Int, leaf, refusal](
        value + 10, env.memory()
    )


def owned(var value: Capture, mut env: Env) -> Outcome[Int, Int]:
    env.calls += 1
    return Outcome[Int, Int].success(value.value)


def error_string(var value: Int) -> String:
    return String(value)


def refusal_string(error: MemoryError) -> String:
    return String(-error.code)


def recover(var value: Exit[Int, String]) -> Exit[Int, Int]:
    try:
        return Exit[Int, Int].success(value^.take())
    except error:
        return Exit[Int, Int].success(99)


def main() raises:
    var storage = PreparedMemory(32, 512)
    var env = Env(PreparedMemory(32, 512), 0, 0)
    var drops = 0
    var raw = Pointer[Int, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=drops))
    )
    var captured_recipe = Effect[Int, Int, Env].unsafe_leaf[
        Capture, captured, refusal
    ](Capture(41, raw), storage)
    assert_equal(env.calls, 0)
    assert_equal(captured_recipe.run(env, Policy()).take(), 41)
    assert_equal(captured_recipe.run(env, Policy()).take(), 41)
    _ = captured_recipe^
    assert_equal(drops, 1)
    var recipe = Effect[Int, Int, Env].leaf[Int, leaf, refusal](1, storage)
    var mapped = recipe^.map[Int, increment, refusal](storage)
    var bound = mapped^.bind[Int, continuation, refusal](storage)
    var final = bound^.map[Int, increment, refusal](storage)
    assert_equal(env.factories, 0)
    assert_equal(final.run(env, Policy()).take(), 13)
    assert_equal(final.run(env, Policy()).take(), 13)
    assert_equal(env.factories, 2)
    assert_equal(env.backing.usage().active, 0)
    var failure = Effect[Int, Int, Env].leaf[Int, failing, refusal](7, storage)
    var skipped = failure^.bind[Int, continuation, refusal](storage)
    var seen = False
    try:
        _ = skipped.run(env, Policy()).take()

    except error:
        seen = True
        assert_equal(error, 7)
    assert_true(seen)
    assert_equal(env.factories, 2)
    var tiny = PreparedMemory(0, 512)
    var refused = Effect[Int, Int, Env].leaf[Int, leaf, refusal](1, tiny)
    var before = env.calls
    seen = False
    try:
        _ = refused.run(env, Policy()).take()

    except error:
        seen = True
        assert_equal(error, -MemoryError.NoSlot)
    assert_true(seen)
    assert_equal(env.calls, before)
    var starved = Env(PreparedMemory(0, 512), 0, 0)
    seen = False
    try:
        _ = final.run(starved, Policy()).take()

    except error:
        seen = True
        assert_equal(error, -MemoryError.NoSlot)
    assert_true(seen)
    assert_equal(starved.calls, 0)
    var once = Effect[Int, Int, Env].unsafe_leaf_once[Capture, owned, refusal](
        Capture(5, raw), storage
    )
    var once_code = 0
    try:
        _ = once.run(starved, Policy()).take()
    except error:
        once_code = error
    assert_equal(once_code, -MemoryError.NoSlot)
    assert_equal(once.run(env, Policy()).take(), 5)
    try:
        _ = once.run(env, Policy()).take()
    except error:
        once_code = error
    assert_equal(once_code, -40)
    assert_equal(drops, 2)
    var original_error = Effect[Int, Int, Env].leaf[Int, failing, refusal](
        7, storage
    )
    var changed = original_error^.map_error[
        String, error_string, refusal_string
    ](storage)
    var recovered = changed^.fold_exit[Int, Int, recover, refusal](storage)
    assert_equal(recovered.run(env, Policy()).take(), 99)
    print(
        "graph: reusable captures, lazy map/bind, typed failure,"
        " construction/run refusal passed"
    )
