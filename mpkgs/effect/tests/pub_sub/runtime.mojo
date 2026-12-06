from effect.concurrent.pub_sub import PreparedPubSub
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def main() raises:
    var hub_memory = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(2, 512)
    var subscribers = PreparedMemory(6, 1024)
    var links = PreparedMemory(2, 512)
    var operations = PreparedMemory(8, 1024)
    var listeners = PreparedMemory(2, 512)
    var hub = PreparedPubSub[Int](
        hub_memory, payloads, subscribers, links, BoundedQueueCapacity(1)
    )
    var first = hub.subscribe()
    var second = hub.subscribe()
    assert_equal(hub.subscriber_count(), 2)
    var publication = hub.publish_value(42, operations)
    var context = RunContext()
    var published = publication.poll(context)
    var report = published.take()
    assert_equal(report^.take().delivered, 2)
    var a = first.take(listeners)
    var b = second.take(listeners)
    var a_ready = a.poll(context)
    var a_outcome = a_ready.take()
    var a_event = a_outcome^.take()
    var a_view = a_event^.take_item()
    var a_value = a_view.take()
    var b_ready = b.poll(context)
    var b_outcome = b_ready.take()
    var b_event = b_outcome^.take()
    var b_view = b_event^.take_item()
    var b_value = b_view.take()
    assert_equal(a_value.value(), 42)
    assert_equal(b_value.value(), 42)
    assert_equal(payloads.usage().active, 1)
    _ = a_value^
    assert_equal(payloads.usage().active, 1)
    _ = b_value^
    assert_equal(payloads.usage().active, 0)
    assert_true(first.close_now())
    assert_true(not first.close_now())
    assert_true(second.close_now())
    assert_equal(hub.subscriber_count(), 0)
    print(
        "shared payload fanout, independent views and subscriber close passed"
    )
