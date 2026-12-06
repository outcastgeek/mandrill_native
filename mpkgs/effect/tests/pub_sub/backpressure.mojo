from effect.concurrent.pub_sub import (
    PreparedPubSub,
    PubSubError,
    PreparedSubscriptionTake,
)
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def read(
    mut operation: PreparedSubscriptionTake[Int], mut context: RunContext
) raises -> Int:
    var ready = operation.poll(context)
    if not ready:
        raise Error("expected ready subscriber")
    var outcome = ready.take()
    var event = outcome^.take()
    var view = event^.take_item()
    if not view:
        raise Error("unexpected subscription end")
    return view.take().value()


def main() raises:
    var hub_memory = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(2, 512)
    var subscribers = PreparedMemory(6, 1024)
    var links = PreparedMemory(4, 512)
    var operations = PreparedMemory(8, 1024)
    var listeners = PreparedMemory(2, 512)
    var hub = PreparedPubSub[Int](
        hub_memory, payloads, subscribers, links, BoundedQueueCapacity(1)
    )
    var a = hub.subscribe()
    var b = hub.subscribe()
    var context = RunContext()
    var first = hub.publish_value(1, operations)
    assert_true(Bool(first.poll(context)))
    var pending = hub.publish_value(2, operations)
    assert_true(not pending.poll(context))
    var first_a = a.take(listeners)
    assert_equal(read(first_a, context), 1)
    assert_true(not pending.poll(context))
    var second_a = a.take(listeners)
    assert_true(not second_a.poll(context))
    var first_b = b.take(listeners)
    assert_equal(read(first_b, context), 1)
    var published = pending.poll(context)
    var report = published.take()
    assert_equal(report^.take().delivered, 2)
    assert_equal(read(second_a, context), 2)
    var second_b = b.take(listeners)
    assert_equal(read(second_b, context), 2)
    assert_equal(payloads.usage().active, 0)

    var third = hub.publish_value(3, operations)
    assert_true(Bool(third.poll(context)))
    var cancelled = hub.publish_value(4, operations)
    assert_true(not cancelled.poll(context))
    var cancellation = RunContext()
    cancelled.request_interrupt()
    var cancelled_ready = cancelled.poll(cancellation)
    var cancelled_result = cancelled_ready.take()
    var code = 0
    try:
        _ = cancelled_result^.take()
    except error:
        code = error.code
    assert_equal(code, PubSubError.interrupted)
    assert_equal(cancellation.interrupted(), False)
    assert_equal(payloads.usage().active, 1)
    var cancelled_take = a.take(listeners)
    cancelled_take.request_interrupt()
    var take_ready = cancelled_take.poll(cancellation)
    var take_result = take_ready.take()
    code = 0
    try:
        _ = take_result^.take()
    except error:
        code = error.code
    assert_equal(code, PubSubError.interrupted)
    var third_a = a.take(listeners)
    assert_equal(read(third_a, context), 3)
    var third_b = b.take(listeners)
    assert_equal(read(third_b, context), 3)
    assert_equal(payloads.usage().active, 0)
    assert_true(a.close_now())
    assert_true(b.close_now())
    print(
        "broadcast waits for every subscriber; cancellation preserves committed"
        " buffers passed"
    )
