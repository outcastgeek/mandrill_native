from effect.concurrent.pub_sub import PreparedPubSub, PubSubError
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def main() raises:
    var hub_memory = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(2, 512)
    var subscribers = PreparedMemory(0, 1024)
    var links = PreparedMemory(0, 512)
    var operations = PreparedMemory(2, 1024)
    var hub = PreparedPubSub[Int](
        hub_memory, payloads, subscribers, links, BoundedQueueCapacity(1)
    )
    var first = hub.admit_publication(operations)
    var code = 0
    var reason = 0
    try:
        _ = hub.admit_publication(operations)
    except error:
        code = error.code
        if case .some(memory) = error.memory:
            reason = memory.code
    assert_equal(code, PubSubError.memory_refused)
    assert_equal(reason, MemoryError.NoSlot)
    assert_equal(payloads.usage().active, 1)
    var operation = first^.start(42)
    var context = RunContext()
    var ready = operation.poll(context)
    var result = ready.take()
    assert_equal(result^.take().delivered, 0)
    assert_equal(payloads.usage().active, 0)
    assert_equal(operations.usage().active, 0)
    var recovered = hub.publish_value(84, operations)
    var recovered_ready = recovered.poll(context)
    var recovered_result = recovered_ready.take()
    assert_equal(recovered_result^.take().delivered, 0)
    assert_equal(payloads.usage().active, 0)
    print(
        "physical publisher bound rolls back payload reservation and recovers"
        " with zero subscribers passed"
    )
