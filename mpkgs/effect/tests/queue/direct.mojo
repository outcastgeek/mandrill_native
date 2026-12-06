from effect.concurrent.queue import PreparedQueue, BoundedQueueCapacity
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def main() raises:
    var state = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(3, 512)
    var operations = PreparedMemory(7, 512)
    var queue = PreparedQueue[Int](state, payloads, BoundedQueueCapacity(1))
    var context = RunContext()
    var first = queue.take(operations)
    var second = queue.take(operations)
    assert_true(not first.poll(context))
    assert_true(not second.poll(context))
    var one = queue.offer_value(11, operations)
    assert_true(Bool(one.poll(context)))
    var two = queue.offer_value(22, operations)
    assert_true(Bool(two.poll(context)))
    context.request_cancel()
    var second_ready = second.poll(context)
    var second_result = second_ready.take()
    var second_item = second_result^.take()
    assert_equal(second_item^.into_inner(), 22)
    var first_ready = first.poll(context)
    var first_result = first_ready.take()
    var first_item = first_result^.take()
    assert_equal(first_item^.into_inner(), 11)
    assert_true(not first.poll(context))
    assert_equal(queue.size_now(), 0)
    assert_equal(payloads.usage().active, 0)
    _ = context^
    assert_equal(operations.usage().active, 0)
    print(
        "FIFO taker assignment, independent delivery and committed cancellation"
        " passed"
    )
