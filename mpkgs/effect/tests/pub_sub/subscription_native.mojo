"""Native subscription awaiting reuses the canonical take and readiness owner."""
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal
from effect.concurrent.pub_sub import (
    PreparedPubSub,
    PreparedSubscriptionTake,
    SubscriptionEvent,
    PubSubError,
)
from effect.concurrent.queue import BoundedQueueCapacity
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.cancellation import Cancellation
from effect.runtime.poll import RunContext


__async def receive(
    mut operation: PreparedSubscriptionTake[Int],
    readiness: PreparedMemory,
) raises -> Outcome[SubscriptionEvent[Int], PubSubError]:
    return __await operation.await_in(readiness)


def main() raises:
    var hubs = PreparedMemory(1, 8192)
    var payloads = PreparedMemory(2, 8192)
    var subscribers = PreparedMemory(8, 8192)
    var links = PreparedMemory(2, 8192)
    var operations = PreparedMemory(32, 8192)
    var listeners = PreparedMemory(8, 8192)
    var readiness = PreparedMemory(2, 8192)
    var empty = PreparedMemory(0, 8192)
    var hub = PreparedPubSub[Int](
        hubs, payloads, subscribers, links, BoundedQueueCapacity(1)
    )
    var subscription = hub.subscribe()
    var taking = subscription.take(listeners)

    # Readiness admission refuses before the first canonical operation poll.
    var denied = create_raising_task(receive(taking, empty))
    var refusal = denied^.wait()
    var refused = 0
    var memory_code = 0
    try:
        _ = refusal^.take()
    except error:
        refused = error.code
        if error.memory:
            memory_code = error.memory.value().code
    assert_equal(refused, PubSubError.memory_refused)
    assert_equal(memory_code, MemoryError.NoSlot)

    # Admit the peer before creating the linear task. Poll is nonraising;
    # consume the task before inspecting either outcome or asserting.
    var context = RunContext()
    var publication = hub.publish_value(42, operations)
    var consumer = create_raising_task(receive(taking, readiness))
    var published = publication.poll(context)
    var received = consumer^.wait()
    var published_outcome = published.take()
    assert_equal(published_outcome^.take().delivered, 1)
    var event = received^.take()
    var first_opt = event^.take_item()
    var first = first_opt.take()
    assert_equal(first.value(), 42)
    assert_equal(readiness.usage().active, 0)
    _ = taking^
    _ = publication^

    # The original contextual token remains observable under the descriptor's
    # independent native poll context, before an already buffered value moves.
    var token_memory = PreparedMemory(4, 8192)
    var token = Cancellation.prepare(token_memory)
    var selected = RunContext()
    selected._external_cancellation = token.try_clone()
    var cancelled_take = subscription.take_with_context(listeners, selected)
    var later = hub.publish_value(77, operations)
    var later_ready = later.poll(context)
    var later_outcome = later_ready.take()
    assert_equal(later_outcome^.take().delivered, 1)
    _ = token.request()
    var cancellation = create_raising_task(receive(cancelled_take, readiness))
    var interrupted = cancellation^.wait()
    var interrupted_code = 0
    try:
        _ = interrupted^.take()
    except error:
        interrupted_code = error.code
    assert_equal(interrupted_code, PubSubError.interrupted)
    var remaining = subscription.take(listeners)
    var rem_ready = remaining.poll(context)
    var rem_outcome = rem_ready.take()
    var retained = rem_outcome^.take()
    var second_opt = retained^.take_item()
    var second = second_opt.take()
    assert_equal(second.value(), 77)
    assert_equal(first.value(), 42)
    _ = second^
    _ = remaining^
    _ = cancelled_take^
    _ = later^
    _ = subscription^
    _ = hub^
    assert_equal(payloads.usage().active, 1)
    assert_equal(first.value(), 42)
    _ = first^
    assert_equal(payloads.usage().active, 0)
