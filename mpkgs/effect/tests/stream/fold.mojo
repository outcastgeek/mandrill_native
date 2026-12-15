from runtime import Source, Env, Item, Policy, on_memory, probe, source
from effect.stream.sink import fold_stream
from effect.core.computation import Exit
from effect.memory.storage import PreparedMemory
from std.testing import assert_equal


@fieldwise_init
struct State(Movable):
    var total: Int


def initial(mut env: Env) -> Exit[State, Int]:
    _ = env.probe._unsafe_mut_pointer()[].initializations.fetch_add(1)
    return Exit[State, Int].success(State(0))


def step(mut state: State, var item: Item) -> Exit[Bool, Int]:
    state.total = state.total * 10 + item.number * 2
    return Exit[Bool, Int].success(True)


def first_two(mut state: State, var item: Item) -> Exit[Bool, Int]:
    state.total += item.number
    return Exit[Bool, Int].success(item.number < 2)


def inspect(value: State) -> Int:
    return value.total


def main() raises:
    var records = PreparedMemory(1, 512)
    var seen = probe(records)
    var env = Env(
        PreparedMemory(16, 1024), PreparedMemory(1, 512), seen.try_clone()
    )
    var construction = PreparedMemory(4, 1024)
    var recipe = fold_stream[
        Int, Source, State, Env, source, initial, step, on_memory
    ](3, construction)
    assert_equal(seen._unsafe_mut_pointer()[].pulls.load(), 0)
    var completed = recipe.run(env, Policy()).take()
    assert_equal(completed.with_value(inspect), 246)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 3)
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 1)
    assert_equal(env.working.usage().active, 1)
    var owned = completed^.into_value()
    assert_equal(owned.total, 246)
    assert_equal(env.working.usage().active, 0)
    var early = fold_stream[
        Int, Source, State, Env, source, initial, first_two, on_memory
    ](100, construction)
    var result = early.run(env, Policy()).take()
    assert_equal(result.with_value(inspect), 3)
    assert_equal(seen._unsafe_mut_pointer()[].items.load(), 5)
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 5)
    print(
        "Sink: admitted move-only fold state, ordered transfer, early"
        " retirement, result lease"
    )
