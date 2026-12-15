from runtime import Source, Env, Item, Policy, on_memory, probe, source, unwrap
from effect.stream.pull import collect_stream, StreamAdmission, StreamBatch
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import RunContext
from std.testing import assert_equal


def main() raises:
    var records = PreparedMemory(1, 512)
    var seen = probe(records)
    # Nine working cells: terminal + pending frame + output/accumulator,
    # source + cleanup, and state + two wakes + driver payload.
    # Holding one cell therefore refuses admission before the source factory.
    var env = Env(
        PreparedMemory(9, 1024), PreparedMemory(2, 512), seen.try_clone()
    )
    var construction = PreparedMemory(2, 1024)
    var recipe = collect_stream[Int, Source, Env, 1, source, on_memory](
        1, construction
    )
    var held = env.working.reserve[Int]().initialize(7)
    var refused = recipe.run(env, Policy())
    assert_equal(refused.is_failure(), True)
    assert_equal(seen._unsafe_mut_pointer()[].factories.load(), 0)
    assert_equal(env.working.usage().active, 1)
    _ = held^
    var retry = recipe.run(env, Policy()).take()
    assert_equal(len(retry), 1)
    _ = retry^
    assert_equal(env.working.usage().active, 0)
    assert_equal(env.payloads.usage().active, 0)

    # Direct admission uses seven cells (source/cleanup plus five retirement
    # cells); preserve the original two spare cells for this payload retry.
    var direct = Env(
        PreparedMemory(9, 1024), PreparedMemory(1, 512), seen.try_clone()
    )
    var admission = StreamAdmission[Source](direct.working)
    var started = admission^.start[Int, Env, source](2, direct)
    var stream = unwrap(started^)
    var context = RunContext()
    var first_poll = stream.poll_next(context)
    var first_exit = first_poll.take()
    var first = unwrap(first_exit^)
    var refused_poll = stream.poll_next(context)
    var refused_exit = refused_poll.take()
    assert_equal(refused_exit.is_failure(), True)
    assert_equal(stream.is_closed(), False)
    _ = first^
    var second_poll = stream.poll_next(context)
    var second_exit = second_poll.take()
    var second = unwrap(second_exit^)
    assert_equal(second.value().number, 2)
    _ = second^
    _ = stream^
    assert_equal(direct.payloads.usage().active, 0)
    print(
        "Stream: real startup refusal skips factory; refused pull retries"
        " unchanged after held payload release"
    )
