from effect.concurrent.deferred import Deferred
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import Outcome
from effect.runtime.poll import RunContext
from std.testing import assert_equal


def main() raises:
    var state_memory = PreparedMemory(1, 512)
    var wait_memory = PreparedMemory(1, 512)
    var deferred = Deferred[Int, Int].prepare(state_memory)
    var cancelled = deferred.wait(wait_memory)
    var refused = False
    try:
        _ = deferred.wait(wait_memory)
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_equal(refused, True)
    var context = RunContext()
    context.request_cancel()
    assert_equal(cancelled.poll(context).or_else(True), False)
    var still_pending = deferred.try_share()
    assert_equal(Bool(still_pending), False)
    _ = cancelled^
    var surviving = deferred.wait(wait_memory)
    var fresh = RunContext()
    assert_equal(Bool(surviving.poll(fresh)), False)
    var duplicate = deferred.publish_expected_outcome(
        Outcome[Int, Int].success(5)
    )
    assert_equal(Bool(duplicate), False)
    assert_equal(surviving.poll(fresh).or_else(False), True)
    _ = surviving^
    var reused = deferred.wait(wait_memory)
    assert_equal(reused.poll(fresh).or_else(False), True)
    print(
        "Deferred: physical waiter refusal, cancellation isolation, slot reuse"
    )
