from runtime import Source, Env, Item, Policy, on_memory, probe
from effect.stream.pull import collect_stream, take_stream, StreamBatch
from effect.core.defect import LibraryDefect
from effect.memory.storage import PreparedMemory
from std.testing import assert_equal


def collection[capacity: Int](count: Int, success: Bool, drops: Int) raises:
    var records = PreparedMemory(1, 512)
    var seen = probe(records)
    var env = Env(
        PreparedMemory(16, 1024), PreparedMemory(4, 512), seen.try_clone()
    )
    var construction = PreparedMemory(2, 1024)
    var recipe = collect_stream[
        Int, Source, Env, capacity, source_factory, on_memory
    ](count, construction)
    var result = recipe.run(env, Policy())
    assert_equal(result.is_success(), success)
    if success:
        var batch = result^.take()
        assert_equal(len(batch), count)
        assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 0)
        _ = batch^
    else:
        var code = result.visit(
            lambda (value: StreamBatch[Item, capacity]) -> Int: 0,
            lambda (error: Int) -> Int: error,
        )
        assert_equal(code, -LibraryDefect.StreamCollectionLimitExceeded.code())
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), Int64(drops))
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 1)
    assert_equal(env.payloads.usage().active, 0)


from runtime import source as source_factory


def main() raises:
    collection[0](0, True, 0)
    collection[0](1, False, 1)
    collection[1](1, True, 1)
    collection[1](2, False, 2)
    var records = PreparedMemory(1, 512)
    var seen = probe(records)
    var env = Env(
        PreparedMemory(16, 1024), PreparedMemory(4, 512), seen.try_clone()
    )
    var construction = PreparedMemory(6, 1024)
    var cold = collect_stream[Int, Source, Env, 2, source_factory, on_memory](
        100, construction
    )
    _ = cold^
    assert_equal(seen._unsafe_mut_pointer()[].factories.load(), 0)
    assert_equal(env.working.usage().active, 0)
    var empty = take_stream[Int, Source, Env, 0, source_factory, on_memory](
        100, construction
    )
    var no_items = empty.run(env, Policy()).take()
    assert_equal(len(no_items), 0)
    assert_equal(seen._unsafe_mut_pointer()[].factories.load(), 0)
    var taking = take_stream[Int, Source, Env, 2, source_factory, on_memory](
        100, construction
    )
    var first_two = taking.run(env, Policy()).take()
    assert_equal(len(first_two), 2)
    assert_equal(seen._unsafe_mut_pointer()[].pulls.load(), 2)
    assert_equal(seen._unsafe_mut_pointer()[].items.load(), 2)
    assert_equal(seen._unsafe_mut_pointer()[].closes.load(), 1)
    assert_equal(seen._unsafe_mut_pointer()[].sources.load(), 1)
    _ = first_two^
    assert_equal(seen._unsafe_mut_pointer()[].drops.load(), 2)
    print(
        "Stream: zero/one/overflow matrix, cold abandonment, early take closes"
        " without over-pull"
    )
