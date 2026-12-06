from effect.concurrent.queue import (
    PreparedQueue,
    BoundedQueueCapacity,
    QueueError,
)
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def make() -> Int:
    return 42


def main() raises:
    var states = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(3, 512)
    var operations = PreparedMemory(3, 512)
    var queue = PreparedQueue[Int](states, payloads, BoundedQueueCapacity(3))
    var context = RunContext()
    var offer = queue.offer_factory(make, operations)
    assert_equal(queue.size_now(), 0)
    assert_true(Bool(offer.poll(context)))
    assert_true(not offer.poll(context))
    var item = queue.try_take_now()
    assert_equal(item.take().into_inner(), 42)
    var cancelled = queue.offer_factory(make, operations)
    cancelled.request_interrupt()
    var cancelled_ready = cancelled.poll(context)
    var cancelled_result = cancelled_ready.take()
    var code = 0
    try:
        _ = cancelled_result^.take()
    except error:
        code = error.code
    assert_equal(code, QueueError.interrupted)
    assert_equal(queue.size_now(), 0)
    assert_equal(payloads.usage().active, 0)
    assert_equal(context.interrupted(), False)
    _ = context^
    var fresh = RunContext()
    for value in range(3):
        var buffered = queue.offer_value(value, operations)
        assert_true(Bool(buffered.poll(fresh)))
    assert_equal(payloads.usage().active, 3)
    queue.shutdown_now(.discard)
    assert_equal(payloads.usage().active, 0)
    var closed = queue.offer_factory(make, operations)
    var closed_ready = closed.poll(fresh)
    var closed_outcome = closed_ready.take()
    code = 0
    try:
        _ = closed_outcome^.take()
    except error:
        code = error.code
    assert_equal(code, QueueError.shutdown)
    assert_equal(payloads.usage().active, 0)
    print(
        "admitted thin factory, pre-start cancellation, iterative buffered"
        " retirement passed"
    )
