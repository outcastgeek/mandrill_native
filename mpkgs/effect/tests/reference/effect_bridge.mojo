from effect.concurrent.reference import (
    AtomicRef,
    HasAtomicRef,
    inspect_reference,
    modify_reference,
    make_reference,
    set_reference_with,
)
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from std.testing import assert_equal


@fieldwise_init
struct State(Movable):
    var number: Int


def read(value: State) -> Int:
    return value.number


struct Env(HasAtomicRef):
    comptime Value = State
    var backing: PreparedMemory
    var cell: AtomicRef[State]
    var factories: Int

    def __init__(
        out self, var cell: AtomicRef[State], capacity: Int = 8
    ) raises MemoryError:
        self.backing = PreparedMemory(capacity, 512)
        self.cell = cell^
        self.factories = 0

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing

    def reference(ref self) -> ref[self] AtomicRef[State]:
        return self.cell


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def interruption(self) -> Int:
        return -1

    def refusal(self, var value: Refusal) -> Int:
        return -100 - value.code

    def provider_failure(self, value: ProviderFailure) -> Int:
        return -200

    def defect(self, var value: Defect) -> Int:
        return -300

    def finalization(self, var value: Finalization[Int]) -> Int:
        return -400


def on_memory(error: MemoryError) -> Int:
    return -900 - error.code


def inspect(value: State) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(value.number)


def modify(value: State) -> Outcome[Tuple[Int, State], Int]:
    return Outcome[Tuple[Int, State], Int].success(
        (value.number, State(value.number + 1))
    )


def failed_modify(value: State) -> Outcome[Tuple[Int, State], Int]:
    return Outcome[Tuple[Int, State], Int].failure(91)


def initial(mut env: Env) -> Outcome[State, Int]:
    env.factories += 1
    return Outcome[State, Int].success(State(10 + env.factories))


def failed_initial(mut env: Env) -> Outcome[State, Int]:
    env.factories += 1
    return Outcome[State, Int].failure(73)


def replacement(mut env: Env) -> Outcome[State, Int]:
    env.factories += 1
    # This reentrant read would deadlock if the factory ran under the value gate.
    return Outcome[State, Int].success(State(env.cell.with_now(read) + 4))


def expected_error(var result: Outcome[Int, Int]) -> Int:
    try:
        _ = result^.take()
    except error:
        return error
    return 0


def main() raises:
    var cells = PreparedMemory(1, 512)
    var admitted = AtomicRef[State].prepare(cells, State(17))
    var reference: AtomicRef[State]
    try:
        reference = admitted^.take()
    except error:
        raise Error("initial reference unexpectedly refused")
    var construction = PreparedMemory(12, 512)
    var env = Env(reference.try_clone())
    var reading = inspect_reference[Env, Int, Int, inspect, on_memory](
        construction
    )
    var modifying = modify_reference[Env, Int, Int, modify, on_memory](
        construction
    )
    var failing = modify_reference[Env, Int, Int, failed_modify, on_memory](
        construction
    )
    var making = make_reference[State, Int, Env, initial, on_memory](
        construction
    )
    var setting = set_reference_with[Env, Int, replacement, on_memory](
        construction
    )
    var failed_making = make_reference[
        State, Int, Env, failed_initial, on_memory
    ](construction)
    assert_equal(env.factories, 0)
    assert_equal(reading.run(env, Errors()).take(), 17)
    assert_equal(modifying.run(env, Errors()).take(), 17)
    assert_equal(reading.run(env, Errors()).take(), 18)
    var failure = failing.run(env, Errors())
    assert_equal(expected_error(failure^), 91)
    assert_equal(reference.with_now(read), 18)
    _ = setting.run(env, Errors()).take()
    assert_equal(reference.with_now(read), 22)
    var first = making.run(env, Errors()).take()
    var second = making.run(env, Errors()).take()
    assert_equal(first.with_now(read), 12)
    assert_equal(second.with_now(read), 13)
    _ = first.replace_now(State(99))
    assert_equal(second.with_now(read), 13)

    var before_failure = env.backing.usage().active
    var expected_failure = failed_making.run(env, Errors())
    var expected_code = expected_failure.visit(
        lambda (value: AtomicRef[State]) -> Int: 0,
        lambda (error: Int) -> Int: error,
    )
    assert_equal(expected_code, 73)
    assert_equal(env.backing.usage().active, before_failure)
    var constrained = Env(reference.try_clone(), 1)
    var refused = making.run(constrained, Errors())
    assert_equal(refused.is_failure(), True)
    var refusal_code = refused.visit(
        lambda (value: AtomicRef[State]) -> Int: 0,
        lambda (error: Int) -> Int: error,
    )
    assert_equal(refusal_code, -100 - MemoryError.NoSlot)
    assert_equal(constrained.factories, 0)
    assert_equal(constrained.backing.usage().active, 0)
    var unavailable = Env(reference.try_clone(), 0)
    var output_refused = modifying.run(unavailable, Errors())
    assert_equal(
        expected_error(output_refused^),
        on_memory(MemoryError(MemoryError.NoSlot)),
    )
    assert_equal(unavailable.backing.usage().active, 0)
    assert_equal(reference.with_now(read), 22)
    print(
        "Reference Effect: cold typed read/update, independent admitted cells,"
        " factory outside gate, real refusal skips factory"
    )
