from effect.concurrent.pub_sub import PreparedPubSub, PubSubError
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def main() raises:
    var hub_memory = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(1, 512)
    var subscribers = PreparedMemory(2, 1024)
    var links = PreparedMemory(1, 512)
    var listeners = PreparedMemory(1, 512)
    var hub = PreparedPubSub[Int](
        hub_memory, payloads, subscribers, links, BoundedQueueCapacity(1)
    )
    var first = hub.subscribe()
    var code = 0
    var memory_code = 0
    try:
        _ = hub.subscribe()
    except error:
        code = error.code
        if case .some(reason) = error.memory:
            memory_code = reason.code
    assert_equal(code, PubSubError.memory_refused)
    assert_equal(memory_code, MemoryError.NoSlot)
    assert_equal(hub.subscriber_count(), 1)
    var waiting = first.take(listeners)
    var context = RunContext()
    assert_true(not waiting.poll(context))
    assert_true(first.close_now())
    _ = first^
    code = 0
    try:
        _ = hub.subscribe()
    except error:
        code = error.code
    assert_equal(code, PubSubError.memory_refused)
    var ended_ready = waiting.poll(context)
    var ended = ended_ready.take()
    assert_true(ended^.take().is_end())
    _ = waiting^
    var recovered = hub.subscribe()
    assert_equal(hub.subscriber_count(), 1)
    assert_true(recovered.close_now())
    assert_equal(hub.subscriber_count(), 0)
    print(
        "physical subscriber limit, pending-take custody and last-owner reuse"
        " passed"
    )
