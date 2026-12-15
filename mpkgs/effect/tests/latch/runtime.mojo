from effect.concurrent.latch import LatchWait, PreparedLatch
from effect.memory.storage import MemoryError, PreparedMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal
from std.runtime._asyncrt import RaisingTask, create_raising_task
from std.time import monotonic, sleep


def cancelled() -> Int:
    return -1


def lost() -> Int:
    return -2


def main() raises:
    prepared_inventory()
    reset_requires_retirement()
    native_waits()
    var flags = PreparedMemory(1, 512)
    var listeners = PreparedMemory(2, 512)
    var latch = PreparedLatch(flags)
    var first = latch.wait[Int, cancelled, lost](listeners)
    var second = latch.wait[Int, cancelled, lost](listeners)
    var refusal = 0
    try:
        _ = latch.wait[Int, cancelled, lost](listeners)
    except error:
        refusal = error.code
    assert_equal(refusal, MemoryError.NoSlot)

    var interrupted = RunContext()
    var watching = RunContext()
    assert_equal(Bool(first.poll(interrupted)), False)
    assert_equal(Bool(second.poll(watching)), False)
    interrupted.request_cancel()
    var failed = first.poll(interrupted)
    if case .some(var failure) = failed^:
        assert_equal(failure.is_failure(), True)
    else:
        raise Error("cancelled listener remained pending")
    assert_equal(latch.is_open(), False)
    assert_equal(listeners.usage().active, 1)

    var replacement = latch.wait[Int, cancelled, lost](listeners)
    assert_equal(latch.open(), True)
    assert_equal(latch.open(), False)
    assert_equal(Bool(second.poll(watching)), True)
    _ = latch^
    assert_equal(Bool(replacement.poll(watching)), True)
    assert_equal(Bool(replacement.poll(watching)), False)
    assert_equal(listeners.usage().active, 0)


def prepared_inventory() raises:
    var memory = PreparedMemory(1, 8192)
    var latch = PreparedLatch.prepare(memory, 2)
    assert_equal(memory.usage().active, 1)
    var first = latch.wait()
    var second = latch.wait().with_context[Int]()
    var refused = False
    try:
        _ = latch.wait()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_equal(refused, True)
    assert_equal(latch.open_now(), True)
    assert_equal(latch.open_now(), False)
    var context = RunContext()
    assert_equal(Bool(first.poll()), True)
    assert_equal(Bool(second.poll(context)), True)
    _ = first^
    _ = second^
    latch.reset()
    assert_equal(latch.is_open(), False)
    _ = latch^
    assert_equal(memory.usage().active, 0)


comptime Wait = LatchWait[Int, cancelled, lost]


__async def observe(mut wait: Wait) raises -> Int:
    var result = __await wait
    if case .some(var outcome) = result^:
        try:
            _ = outcome^.take()
        except error:
            return error
        return 0
    raise Error("missing latch outcome")


def registered(wait: Wait) -> Bool:
    ref waiter = wait._waiter.value()
    var state = waiter._unsafe_state._unsafe_mut_pointer()
    var record = waiter._unsafe_record._unsafe_mut_pointer()
    var deadline = monotonic() + 5_000_000_000
    while monotonic() < deadline:
        state[].acquire()
        var pending = Bool(record[].handle)
        state[].release()
        if pending:
            return True
        sleep(0.000001)
    return False


def take_task(var task: RaisingTask[Int, ...]) -> Int:
    try:
        return task^.wait()
    except:
        return -99


def native_waits() raises:
    var flags = PreparedMemory(1, 512)
    var listeners = PreparedMemory(3, 512)
    var latch = PreparedLatch(flags)
    var first = latch.wait[Int, cancelled, lost](listeners)
    var second = latch.wait[Int, cancelled, lost](listeners)
    var withdrawn = latch.wait[Int, cancelled, lost](listeners)
    var cancellation = withdrawn.cancellation()
    var first_task = create_raising_task(observe(first))
    var second_task = create_raising_task(observe(second))
    var cancelled_task = create_raising_task(observe(withdrawn))
    var all_registered = (
        registered(first) and registered(second) and registered(withdrawn)
    )
    cancellation.cancel()
    var cancelled_result = take_task(cancelled_task^)
    var was_closed = not latch.is_open()
    var opened_once = latch.open() and not latch.open()
    var first_result = take_task(first_task^)
    var second_result = take_task(second_task^)

    assert_equal(all_registered, True)
    assert_equal(cancelled_result, -1)
    assert_equal(was_closed, True)
    assert_equal(opened_once, True)
    assert_equal(first_result, 0)
    assert_equal(second_result, 0)
    _ = cancellation^
    assert_equal(listeners.usage().active, 0)


def reset_requires_retirement() raises:
    var flags = PreparedMemory(1, 512)
    var listeners = PreparedMemory(1, 512)
    var latch = PreparedLatch(flags)
    var alias = latch.try_clone()
    assert_equal(alias.open(), True)
    var busy = 0
    try:
        latch.reset()
    except error:
        busy = error.code
    assert_equal(busy, MemoryError.Busy)
    assert_equal(latch.is_open(), True)
    _ = alias^

    var wait = latch.wait[Int, cancelled, lost](listeners)
    busy = 0
    try:
        latch.reset()
    except error:
        busy = error.code
    assert_equal(busy, MemoryError.Busy)
    assert_equal(latch.is_open(), True)
    var context = RunContext()
    assert_equal(Bool(wait.poll(context)), True)
    _ = wait^

    latch.reset()
    assert_equal(latch.is_open(), False)
    var next = latch.wait[Int, cancelled, lost](listeners)
    assert_equal(Bool(next.poll(context)), False)
    assert_equal(latch.open(), True)
    assert_equal(Bool(next.poll(context)), True)
    _ = next^
    _ = latch^
    assert_equal(flags.usage().active, 0)
    assert_equal(listeners.usage().active, 0)
