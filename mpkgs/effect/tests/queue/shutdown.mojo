from effect.concurrent.queue import (
    PreparedQueue,
    BoundedQueueCapacity,
    QueueError,
)
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def interruption_ordering() raises:
    for before in range(2):
        var states = PreparedMemory(2, 1024)
        var payloads = PreparedMemory(2, 512)
        # One waiter, its notice and the shared context cancellation owner.
        var operations = PreparedMemory(3, 512)
        var offers = PreparedQueue[Int](
            states, payloads, BoundedQueueCapacity(1)
        )
        var context = RunContext()
        var committed = offers.offer_value(1, operations)
        assert_true(Bool(committed.poll(context)))
        var pending = offers.offer_value(2, operations)
        assert_true(not pending.poll(context))
        if before == 0:
            pending.request_interrupt()
        offers.shutdown_now(.drain)
        if before == 1:
            pending.request_interrupt()
        var ready = pending.poll(context)
        var code = 0
        try:
            _ = ready.take().take()
        except error:
            code = error.code
        assert_equal(
            code, QueueError.interrupted if before == 0 else QueueError.shutdown
        )
        offers.shutdown_now(.discard)
        var takes = PreparedQueue[Int](
            states, payloads, BoundedQueueCapacity(1)
        )
        var taking = takes.take(operations)
        assert_true(not taking.poll(context))
        if before == 0:
            taking.request_interrupt()
        takes.shutdown_now(.discard)
        if before == 1:
            taking.request_interrupt()
        var taken = taking.poll(context)
        code = 0
        try:
            _ = taken.take().take()
        except error:
            code = error.code
        assert_equal(
            code, QueueError.interrupted if before == 0 else QueueError.shutdown
        )
        assert_equal(payloads.usage().active, 0)
        _ = context^
        assert_equal(operations.usage().active, 0)


def main() raises:
    interruption_ordering()
    var states = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(3, 512)
    var operations = PreparedMemory(4, 512)
    var queue = PreparedQueue[Int](states, payloads, BoundedQueueCapacity(1))
    var context = RunContext()
    var first = queue.offer_value(7, operations)
    assert_true(Bool(first.poll(context)))
    var pending = queue.offer_value(9, operations)
    assert_true(not pending.poll(context))
    queue.shutdown_now(.drain)
    assert_equal(queue.size_now(), 1)
    assert_equal(payloads.usage().active, 1)
    var failed = pending.poll(context)
    var failure = failed.take()
    var code = 0
    try:
        _ = failure^.take()
    except error:
        code = error.code
    assert_equal(code, QueueError.shutdown)
    var buffered = queue.take(operations)
    var buffered_ready = buffered.poll(context)
    var buffered_outcome = buffered_ready.take()
    var buffered_item = buffered_outcome^.take()
    assert_equal(buffered_item^.into_inner(), 7)
    var closed = queue.take(operations)
    var closed_ready = closed.poll(context)
    var closed_outcome = closed_ready.take()
    code = 0
    try:
        _ = closed_outcome^.take()
    except error:
        code = error.code
    assert_equal(code, QueueError.shutdown)
    queue.shutdown_now(.discard)
    queue.shutdown_now(.discard)
    assert_equal(payloads.usage().active, 0)
    print(
        "Drain retains committed buffer, rejects pending work and future empty"
        " takes passed"
    )
