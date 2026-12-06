from effect.time.clock_wait import PreparedClock
from effect.time.sleep_clock import ClockError, PreparedSleepClock
from effect.time.schedule import Duration
from effect.memory.storage import MemoryError, PreparedMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true, assert_false


def verify_pre_cancelled(duration: Duration, memory: PreparedMemory) raises:
    var metadata = PreparedMemory(4, 1024)
    var clock = PreparedClock(metadata)
    var selected = PreparedSleepClock(clock.try_clone())
    var cancelled = RunContext()
    cancelled.request_cancel()
    var operation = selected.sleep(duration, cancelled, memory)
    # Cancellation is checked before allocating or registering a timer.
    assert_equal(clock.pending(), 0)
    assert_equal(memory.usage().active, 0)
    # The returned operation retains interruption independently of the caller
    # supplying the same cancelled context on its first poll.
    var fresh = RunContext()
    var ready = operation.poll(fresh)
    assert_true(Bool(ready))
    var result = ready.take()
    var interrupted = False
    try:
        _ = result^.take()
    except error:
        interrupted = error.kind() == ClockError.Interrupted
    assert_true(interrupted)
    assert_false(Bool(operation.poll(fresh)))


def main() raises:
    var available = PreparedMemory(4, 1024)
    verify_pre_cancelled(Duration(5), available)
    var exhausted = PreparedMemory(0, 1024)
    verify_pre_cancelled(Duration(5), exhausted)
    verify_pre_cancelled(Duration(), exhausted)

    # An uncancelled wait still reports physical refusal from selected memory.
    var metadata = PreparedMemory(4, 1024)
    var clock = PreparedClock(metadata)
    var selected = PreparedSleepClock(clock.try_clone())
    var context = RunContext()
    var refused = False
    try:
        var operation = selected.sleep(Duration(5), context, exhausted)
        _ = operation^
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    assert_equal(clock.pending(), 0)
