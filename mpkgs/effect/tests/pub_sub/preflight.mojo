from effect.concurrent.pub_sub import PreparedPubSub, PubSubError
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def main() raises:
    var hub_memory = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(1, 512)
    var subscribers = PreparedMemory(6, 1024)
    var links = PreparedMemory(2, 512)
    var operations = PreparedMemory(5, 1024)
    var listeners = PreparedMemory(2, 512)
    var hub = PreparedPubSub[Int](
        hub_memory, payloads, subscribers, links, BoundedQueueCapacity(1)
    )
    var first = hub.subscribe()
    var second = hub.subscribe()
    var blocker = operations.reserve[Int]().initialize(0)
    var code = 0
    var reason = 0
    try:
        var publication = hub.publish_value(42, operations)
        var context = RunContext()
        var failed_ready = publication.poll(context)
        var failed = failed_ready.take()
        _ = failed^.take()
        _ = publication^
    except error:
        code = error.code
        if case .some(memory) = error.memory:
            reason = memory.code
    assert_equal(code, PubSubError.memory_refused)
    assert_equal(reason, MemoryError.NoSlot)
    assert_equal(payloads.usage().active, 0)
    assert_equal(operations.usage().active, 1)
    assert_equal(links.usage().active, 2)
    var context = RunContext()
    var a = first.take(listeners)
    var b = second.take(listeners)
    assert_true(not a.poll(context))
    assert_true(not b.poll(context))
    _ = blocker^
    var retry = hub.publish_value(84, operations)
    var published_ready = retry.poll(context)
    var report = published_ready.take()
    assert_equal(report^.take().delivered, 2)
    var a_ready = a.poll(context)
    var a_result = a_ready.take()
    var a_event = a_result^.take()
    var a_item = a_event^.take_item()
    assert_equal(a_item.take().value(), 84)
    var b_ready = b.poll(context)
    var b_result = b_ready.take()
    var b_event = b_result^.take()
    var b_item = b_event^.take_item()
    assert_equal(b_item.take().value(), 84)
    assert_equal(payloads.usage().active, 0)
    assert_true(first.close_now())
    assert_true(second.close_now())
    print(
        "second fanout link refusal rolls back before all subscriber mutations;"
        " release/retry passed"
    )
