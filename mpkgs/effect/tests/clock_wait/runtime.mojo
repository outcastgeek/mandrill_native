from effect.time.clock_wait import (
    PreparedClock,
    ClockTick,
    ClockWait,
    ClockSleep,
    ClockWaitError,
    ClockAdvance,
)
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory, MemoryError
from effect.time.schedule import Duration
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true, assert_false, TestSuite
from std.runtime._asyncrt import create_raising_task
from std.time import monotonic, sleep
from std.utils.lock import BlockingScopedLock


def discard_tick(var tick: ClockTick):
    pass


def discard_wait(var wait: ClockWait):
    pass


__async def await_tick(
    mut wait: ClockWait,
) raises -> Outcome[ClockTick, ClockWaitError]:
    return __await wait


def awaiting_native(wait: ClockWait) -> Bool:
    var state = wait._state.value()._unsafe_mut_pointer()
    var deadline = monotonic() + 5_000_000_000
    while monotonic() < deadline:
        with BlockingScopedLock(state[].gate):
            if wait._timer.value().value().waiter:
                return True
        sleep(0.000001)
    return False


def drive_tick(mut advance: ClockAdvance) -> Bool:
    try:
        return not advance.poll()
    except:
        return False


def test_native_timer_keeps_tick_until_acknowledgment() raises:
    var memory = PreparedMemory(8, 1024)
    var clock = PreparedClock(memory)
    var wait = clock.sleep(memory, Duration(5))
    var advance = clock.advance(memory, Duration(10))
    var task = create_raising_task(await_tick(wait))
    var registered = awaiting_native(wait)
    var started = drive_tick(advance)
    var result = task^.wait()
    var tick = result^.take()
    assert_true(registered)
    assert_true(started)
    assert_equal(clock.now(), Duration(5))
    assert_false(advance.poll())
    discard_tick(tick^)
    assert_true(advance.poll())
    assert_equal(clock.now(), Duration(10))
    _ = advance^
    _ = wait^
    _ = clock^
    assert_equal(memory.usage().active, 0)


def test_tick_blocks_advance() raises:
    var memory = PreparedMemory(8, 1024)
    var clock = PreparedClock(memory)
    var wait = clock.sleep(memory, Duration(5))
    var context = RunContext()
    assert_false(Bool(wait.poll(context)))
    assert_equal(clock.pending(), 1)
    var advance = clock.advance(memory, Duration(10))
    assert_false(advance.poll())
    assert_equal(clock.now(), Duration(5))
    var ready = wait.poll(context)
    assert_true(Bool(ready))
    var outcome = ready.take()
    var tick = outcome^.take()
    assert_false(advance.poll())
    discard_tick(tick^)
    assert_true(advance.poll())
    assert_equal(clock.now(), Duration(10))
    assert_equal(clock.pending(), 0)
    assert_equal(memory.usage().active, 1)
    _ = clock


def test_refusal_before_registration() raises:
    var memory = PreparedMemory(1, 1024)
    var clock = PreparedClock(memory)
    var failed = False
    try:
        var wait = clock.sleep(memory, Duration(5))
        _ = wait^
    except error:
        assert_equal(error.code, ClockWaitError.Memory)
        assert_equal(error.memory_code, MemoryError.NoSlot)
        failed = True
    assert_true(failed)
    assert_equal(clock.pending(), 0)
    var immediate = clock.sleep(memory, Duration())
    var context = RunContext()
    var ready = immediate.poll(context)
    var outcome = ready.take()
    var tick = outcome^.take()
    discard_tick(tick^)
    assert_equal(memory.usage().active, 1)
    _ = clock


def test_cancel_unlinks_registration() raises:
    var memory = PreparedMemory(4, 1024)
    var clock = PreparedClock(memory)
    var wait = clock.sleep(memory, Duration(5))
    var context = RunContext()
    context.request_cancel()
    var ready = wait.poll(context)
    var result = ready.take()
    var failed = False
    try:
        _ = result^.take()
    except error:
        assert_equal(error.code, ClockWaitError.Interrupted)
        failed = True
    assert_true(failed)
    assert_equal(clock.pending(), 0)
    var advance = clock.advance(memory, Duration(10))
    assert_true(advance.poll())
    assert_equal(memory.usage().active, 1)
    _ = clock


def test_sleep_interrupt_without_context_cancellation() raises:
    var memory = PreparedMemory(4, 1024)
    var clock = PreparedClock(memory)
    var operation = ClockSleep[Int].prepare(clock, memory, Duration(5))
    var context = RunContext()
    assert_false(Bool(operation.poll(context)))
    assert_equal(clock.pending(), 1)
    operation.request_interrupt()
    operation.request_interrupt()
    assert_equal(clock.pending(), 0)
    assert_equal(memory.usage().active, 1)
    var ready = operation.poll(context)
    var result = ready.take()
    var interrupted = False
    try:
        _ = result^.take()
    except reason:
        interrupted = reason.is_interrupted()
    assert_true(interrupted)
    assert_false(context.interrupted())
    var advance = clock.advance(memory, Duration(10))
    assert_true(advance.poll())
    assert_equal(clock.now(), Duration(10))
    assert_equal(memory.usage().active, 1)
    _ = clock^


def test_equal_deadlines_registration_order() raises:
    var memory = PreparedMemory(6, 1024)
    var clock = PreparedClock(memory)
    var first = clock.sleep(memory, Duration(5))
    var second = clock.sleep(memory, Duration(5))
    var advance = clock.advance(memory, Duration(10))
    var context = RunContext()
    assert_false(advance.poll())
    assert_false(Bool(second.poll(context)))
    var ready = first.poll(context)
    var outcome = ready.take()
    var tick = outcome^.take()
    assert_false(advance.poll())
    discard_tick(tick^)
    assert_false(advance.poll())
    var ready2 = second.poll(context)
    var outcome2 = ready2.take()
    var tick2 = outcome2^.take()
    discard_tick(tick2^)
    assert_true(advance.poll())
    assert_equal(clock.now(), Duration(10))
    assert_equal(memory.usage().active, 1)
    _ = clock^


def test_advances_are_relative_when_selected() raises:
    var memory = PreparedMemory(4, 1024)
    var clock = PreparedClock(memory)
    var first = clock.advance(memory, Duration(5))
    var second = clock.advance(memory, Duration(7))
    assert_false(second.poll())
    assert_true(first.poll())
    assert_equal(clock.now(), Duration(5))
    assert_true(second.poll())
    assert_equal(clock.now(), Duration(12))
    assert_equal(memory.usage().active, 1)
    _ = clock


def test_overflow_rolls_back_before_registration() raises:
    var memory = PreparedMemory(4, 1024)
    var clock = PreparedClock(memory, Duration.maximum())
    var refused = False
    try:
        var wait = clock.sleep(memory, Duration(1))
        _ = wait^
    except error:
        assert_equal(error.code, ClockWaitError.Overflow)
        refused = True
    assert_true(refused)
    assert_equal(clock.pending(), 0)
    var advance = clock.advance(memory, Duration(1))
    refused = False
    try:
        _ = advance.poll()
    except error:
        assert_equal(error.code, ClockWaitError.Overflow)
        refused = True
    assert_true(refused)
    assert_equal(clock.now(), Duration.maximum())
    assert_equal(memory.usage().active, 1)
    _ = clock


def test_cancel_elapsed_acknowledges_tick() raises:
    var memory = PreparedMemory(4, 1024)
    var clock = PreparedClock(memory)
    var wait = clock.sleep(memory, Duration(5))
    var advance = clock.advance(memory, Duration(10))
    assert_false(advance.poll())
    var context = RunContext()
    context.request_cancel()
    var ready = wait.poll(context)
    var outcome = ready.take()
    assert_true(outcome.is_failure())
    assert_true(advance.poll())
    assert_equal(clock.now(), Duration(10))
    assert_equal(memory.usage().active, 1)
    _ = clock^


def test_drop_wait_unlinks_and_reuses_slot() raises:
    var memory = PreparedMemory(2, 1024)
    var clock = PreparedClock(memory)
    var wait = clock.sleep(memory, Duration(5))
    assert_equal(clock.pending(), 1)
    discard_wait(wait^)
    assert_equal(clock.pending(), 0)
    var retry = clock.sleep(memory, Duration(5))
    assert_equal(clock.pending(), 1)
    discard_wait(retry^)
    assert_equal(memory.usage().active, 1)
    _ = clock


def test_shared_owner_refusal_rolls_back_before_registration() raises:
    var memory = PreparedMemory(8, 1024, owner_limit=3)
    var clock = PreparedClock(memory)
    var refused = False
    try:
        var wait = clock.sleep(memory, Duration(1))
        _ = wait^
    except error:
        assert_equal(error.code, ClockWaitError.Memory)
        assert_equal(error.memory_code, MemoryError.OwnerLimit)
        refused = True
    assert_true(refused)
    assert_equal(clock.pending(), 0)
    assert_equal(memory.usage().active, 1)
    var immediate = clock.sleep(memory, Duration())
    var context = RunContext()
    var ready = immediate.poll(context)
    var outcome = ready.take()
    discard_tick(outcome^.take())
    _ = clock


def produce_tick(memory: PreparedMemory) raises ClockWaitError -> ClockTick:
    var clock = PreparedClock(memory)
    var wait = clock.sleep(memory, Duration(5))
    var advance = clock.advance(memory, Duration(10))
    _ = advance.poll()
    var context = RunContext()
    var ready = wait.poll(context)
    var outcome = ready.take()
    return outcome^.take()


def test_tick_retains_clock_and_withdrawn_advance() raises:
    var memory = PreparedMemory(4, 1024)
    var tick = produce_tick(memory)
    assert_equal(memory.usage().active, 2)
    discard_tick(tick^)
    assert_equal(memory.usage().active, 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
