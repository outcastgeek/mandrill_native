from effect.concurrent.pub_sub import (
    PreparedPubSub,
    PubSubError,
    PubSubOptions,
    PubSubOverflow,
    ReplayPolicy,
    PreparedPubSubCapacity,
)
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError
from effect.concurrent.pub_sub_capacity import PubSubShutdownCapacity
from effect.concurrent.pub_sub_bound.shutdown import PubSubShutdownMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def selected_scratch() raises:
    var hub_memory = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(1, 512)
    var subscribers = PreparedMemory(2, 1024)
    var links = PreparedMemory(1, 512)
    # One publication row, three bounded buffers and one control cell.
    var operations = PreparedMemory(6, 1024)
    var hub = PreparedPubSub[Int](
        hub_memory, payloads, subscribers, links, BoundedQueueCapacity(1)
    )
    var subscription = hub.subscribe()
    var code = 0
    try:
        _ = hub.shutdown_native_now(.discard)
    except error:
        code = error.code
    assert_equal(code, MemoryError.ConstructionUnbound)
    assert_true(not hub.is_shutdown())
    var context = RunContext()
    var publication = hub.publish_value(42, operations)
    var ready = publication.poll(context)
    var published = ready.take()
    assert_equal(published^.take().delivered, 1)
    var plan = MemoryPlan(65536)
    var missing_subscriber = PubSubShutdownMemory[Int].prepare(
        plan, PubSubShutdownCapacity(UInt(1), UInt(0), UInt(1))
    )
    var first = missing_subscriber.bind(hub)
    code = 0
    try:
        _ = first.shutdown_now(.discard)
    except error:
        assert_equal(error.code, PubSubError.memory_refused)
        if case .some(reason) = error.memory:
            code = reason.code
    assert_equal(code, MemoryError.NoSlot)
    assert_true(not hub.is_shutdown())
    assert_equal(hub.subscriber_count(), 1)
    assert_equal(payloads.usage().active, 1)
    var missing_retired = PubSubShutdownMemory[Int].prepare(
        plan, PubSubShutdownCapacity(UInt(1), UInt(1), UInt(0))
    )
    var second = missing_retired.bind(hub)
    code = 0
    try:
        _ = second.shutdown_now(.discard)
    except error:
        assert_equal(error.code, PubSubError.memory_refused)
        if case .some(reason) = error.memory:
            code = reason.code
    assert_equal(code, MemoryError.NoSlot)
    assert_true(not hub.is_shutdown())
    assert_equal(payloads.usage().active, 1)
    var selected = PubSubShutdownMemory[Int].prepare(
        plan, PubSubShutdownCapacity(UInt(1), UInt(1), UInt(1))
    )
    var shutdown = selected.bind(hub)
    assert_true(shutdown.shutdown_now(.discard))
    assert_true(not shutdown.shutdown_now(.drain))
    assert_equal(payloads.usage().active, 0)
    assert_equal(hub.subscriber_count(), 1)
    assert_true(subscription.close_now())
    assert_true(not subscription.close_now())
    assert_equal(hub.subscriber_count(), 0)


def prepared_root_scratch() raises:
    var plan = MemoryPlan(262144)
    var options = PubSubOptions(
        BoundedQueueCapacity(1),
        PubSubOverflow.backpressure,
        ReplayPolicy.none(),
    )
    var capacity = PreparedPubSubCapacity(1, 1, 1, 1)
    var hub: PreparedPubSub[Int]
    try:
        hub = PreparedPubSub[Int].prepare(plan, options, capacity)
    except error:
        raise Error("prepared root shutdown fixture admission", error.kind())
    var subscription = hub.subscribe()
    var operations = PreparedMemory(6, 1024)
    var listeners = PreparedMemory(1, 512)
    var context = RunContext()
    var publication = hub.publish_value(42, operations)
    var published_ready = publication.poll(context)
    var published_outcome = published_ready.take()
    assert_equal(published_outcome^.take().delivered, 1)
    assert_true(hub.shutdown_native_now(.drain))
    assert_true(not hub.shutdown_native_now(.discard))
    assert_equal(hub.subscriber_count(), 1)
    var taking = subscription.take(listeners)
    var taking_ready = taking.poll(context)
    var taking_outcome = taking_ready.take()
    var event = taking_outcome^.take()
    var item_opt = event^.take_item()
    var item = item_opt.take()
    assert_equal(item.value(), 42)
    _ = item^
    var ended = subscription.take(listeners)
    var ended_ready = ended.poll(context)
    var ended_outcome = ended_ready.take()
    assert_true(ended_outcome^.take().is_end())
    assert_true(subscription.close_now())
    assert_equal(hub.subscriber_count(), 0)


def main() raises:
    selected_scratch()
    prepared_root_scratch()
    var hub_memory = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(1, 512)
    var subscribers = PreparedMemory(2, 1024)
    var links = PreparedMemory(1, 512)
    var operations = PreparedMemory(6, 1024)
    var listeners = PreparedMemory(1, 512)
    var hub = PreparedPubSub[Int](
        hub_memory, payloads, subscribers, links, BoundedQueueCapacity(1)
    )
    var subscription = hub.subscribe()
    var context = RunContext()
    var publication = hub.publish_value(42, operations)
    assert_true(Bool(publication.poll(context)))
    var empty_shutdown = PreparedMemory(0, 1024)
    var refused = 0
    try:
        _ = hub.shutdown_checked(.discard, empty_shutdown)
    except error:
        assert_equal(error.code, PubSubError.memory_refused)
        if case .some(reason) = error.memory:
            refused = reason.code
    assert_equal(refused, MemoryError.NoSlot)
    assert_true(not hub.is_shutdown())
    assert_equal(payloads.usage().active, 1)
    # Drain needs one subscriber-owner array and no retired-value array.
    var shutdown_memory = PreparedMemory(1, 1024)
    assert_true(hub.shutdown_checked(.drain, shutdown_memory))
    assert_true(not hub.shutdown_checked(.discard, empty_shutdown))
    assert_true(not hub.shutdown_now(.discard))
    assert_equal(payloads.usage().active, 1)
    var take = subscription.take(listeners)
    var ready = take.poll(context)
    var result = ready.take()
    var event = result^.take()
    var view = event^.take_item()
    var value = view.take()
    assert_equal(value.value(), 42)
    _ = value^
    assert_equal(payloads.usage().active, 0)
    var ended = subscription.take(listeners)
    var end_ready = ended.poll(context)
    var end_outcome = end_ready.take()
    assert_true(end_outcome^.take().is_end())
    var code = 0
    try:
        _ = hub.subscribe()
    except error:
        code = error.code
    assert_equal(code, PubSubError.shutdown)
    var late = hub.publish_value(43, operations)
    var failed_ready = late.poll(context)
    var failed = failed_ready.take()
    code = 0
    try:
        _ = failed^.take()
    except error:
        code = error.code
    assert_equal(code, PubSubError.shutdown)
    assert_equal(payloads.usage().active, 0)
    print(
        "first Drain policy retains buffer, yields End, and closes admission"
        " passed"
    )
