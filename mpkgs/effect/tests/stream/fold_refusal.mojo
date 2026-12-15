from runtime import Source, Env, Policy, on_memory, probe, source
from fold import State, initial, step
from effect.stream.sink import FoldValue, fold_stream
from effect.core.computation import Exit
from effect.core.outcome import FailureReason
from effect.memory.storage import PreparedMemory
from std.testing import assert_equal


def fail(mut state: State, var item: Source.Item) -> Exit[Bool, Int]:
    return Exit[Bool, Int].failure(FailureReason[Int].expected(13))


def main() raises:
    var records = PreparedMemory(1, 512)
    var seen = probe(records)
    # Nine working cells: terminal + pending frame + output/accumulator,
    # source + cleanup, and state + two wakes + driver payload.
    # Holding one cell therefore refuses admission before either callback.
    var env = Env(
        PreparedMemory(9, 1024), PreparedMemory(1, 512), seen.try_clone()
    )
    var construction = PreparedMemory(4, 1024)
    var recipe = fold_stream[
        Int, Source, State, Env, source, initial, step, on_memory
    ](3, construction)
    var held = env.working.reserve[Int]().initialize(7)
    var refused = recipe.run(env, Policy())
    assert_equal(refused.is_failure(), True)
    assert_equal(seen._unsafe_mut_pointer()[].initializations.load(), 0)
    assert_equal(seen._unsafe_mut_pointer()[].factories.load(), 0)
    assert_equal(env.working.usage().active, 1)
    _ = held^
    var retry = recipe.run(env, Policy()).take()
    assert_equal(seen._unsafe_mut_pointer()[].initializations.load(), 1)
    _ = retry^
    assert_equal(env.working.usage().active, 0)
    var failing = fold_stream[
        Int, Source, State, Env, source, initial, fail, on_memory
    ](100, construction)
    var failed = failing.run(env, Policy())
    var code = failed.visit(
        lambda (value: FoldValue[State]) -> Int: 0,
        lambda (error: Int) -> Int: error,
    )
    assert_equal(code, 13)
    assert_equal(env.working.usage().active, 0)
    assert_equal(env.payloads.usage().active, 0)
    assert_equal(seen._unsafe_mut_pointer()[].items.load(), 4)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 4)
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 2)
    print(
        "Sink: admission before initializer, release/retry, expected step"
        " failure retires state and upstream"
    )
