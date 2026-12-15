from std.testing import assert_equal, assert_false, assert_true

from effect.concurrent.gate import PreparedGate
from effect.memory.storage import MemoryError, PreparedMemory
from effect.runtime.poll import RunContext
from effect.concurrent.semaphore import SemaphoreError


def main() raises:
    var state = PreparedMemory(1, PreparedGate.storage_bytes(0))
    var waiters = PreparedMemory(1, 512)
    var gate = PreparedGate(state, waiters)
    var retained = gate.try_clone()
    var context = RunContext()
    var entered = gate.enter()
    var ready = entered.poll(context)
    var permit = ready.take().take()
    assert_equal(waiters.usage().active, 0)

    var first = retained.enter()
    assert_false(Bool(first.poll(context)))
    assert_equal(waiters.usage().active, 1)
    var refused = 0
    try:
        _ = gate.enter()
    except error:
        if case .some(memory) = error.memory:
            refused = memory.code
    assert_equal(refused, MemoryError.NoSlot)

    _ = first^
    assert_equal(waiters.usage().active, 0)
    var second = retained.enter()
    assert_false(Bool(second.poll(context)))
    assert_true(permit.release_now())
    var next = second.poll(context)
    var next_permit = next.take().take()
    var closing = gate.enter()
    assert_true(retained.close_now())
    assert_false(gate.close_now())
    var closed = closing.poll(context)
    var closed_code = 0
    try:
        _ = closed.take().take()
    except error:
        closed_code = error.code
    assert_equal(closed_code, SemaphoreError.closed)
    assert_true(next_permit.release_now())
    assert_equal(waiters.usage().active, 0)
    _ = gate^
    _ = retained^
    assert_equal(state.usage().active, 0)

    var layout_error = 0
    try:
        _ = PreparedGate.storage_bytes(Int.max)
    except error:
        layout_error = error.code
    assert_equal(layout_error, MemoryError.ArithmeticOverflow)
    var backing = PreparedMemory(1, 8192)
    var provisioned = PreparedGate.prepare(backing, 0)
    var entry = provisioned.enter()
    var entered_now = entry.poll(context)
    var scoped_permit = entered_now.take().take()
    var bounded = False
    try:
        _ = provisioned.enter()
    except error:
        bounded = error.code == SemaphoreError.memory_refused
    assert_true(bounded)
    _ = scoped_permit^
    _ = provisioned^
    assert_equal(backing.usage().active, 0)
    print(
        "gate: exclusive entry, waiter exhaustion, retirement, close and"
        " checked layout passed"
    )
