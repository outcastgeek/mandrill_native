from effect.concurrent.queue import (
    PreparedQueue,
    BoundedQueueCapacity,
    QueueShutdown,
)
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def main() raises:
    var state = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(4, 512)
    var operations = PreparedMemory(5, 512)
    var queue = PreparedQueue[Int](state, payloads, BoundedQueueCapacity(1))
    var context = RunContext()
    var first = queue.offer_value(7, operations)
    assert_equal(queue.size_now(), 0)
    assert_true(Bool(first.poll(context)))
    var second = queue.offer_value(9, operations)
    assert_true(not second.poll(context))
    var first_item = queue.try_take_now()
    assert_equal(first_item.take().into_inner(), 7)
    assert_true(Bool(second.poll(context)))
    var second_item = queue.try_take_now()
    assert_equal(second_item.take().into_inner(), 9)
    assert_equal(payloads.usage().active, 0)
    var take = queue.take(operations)
    assert_true(not take.poll(context))
    var direct = queue.offer_value(13, operations)
    assert_true(Bool(direct.poll(context)))
    var ready = take.poll(context)
    var result = ready.take()
    var item = result^.take()
    assert_equal(item^.into_inner(), 13)
    assert_equal(queue.size_now(), 0)
    queue.shutdown_now(.drain)
    print(
        "FIFO buffering, backpressure, direct transfer, and cell recovery"
        " passed"
    )
    assert_equal(payloads.usage().active, 0)
