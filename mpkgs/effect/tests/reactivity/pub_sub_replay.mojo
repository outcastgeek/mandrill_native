"""Bounded replay uses the same committed payloads and subscriber queues."""
from std.testing import assert_equal, assert_true
from effect.concurrent.pub_sub import (
    PreparedPubSub,
    PreparedSubscription,
    ReplayPolicy,
    PubSubOverflow,
    PubSubShutdown,
    PubSubError,
    PubSubOptions,
    PreparedPubSubCapacity,
    PreparedPubSubDemand,
)
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError
from effect.runtime.poll import RunContext
from effect.runtime.wake import _RunWake


@fieldwise_init
struct Payload(Movable):
    var number: Int


def publish(
    hub: PreparedPubSub[Payload], number: Int, memory: PreparedMemory
) raises:
    var operation = hub.publish_value(Payload(number), memory)
    var context = RunContext()
    var ready = operation.poll(context)
    assert_true(Bool(ready))
    var outcome = ready.take()
    _ = outcome^.take()


def next(
    subscription: PreparedSubscription[Payload], memory: PreparedMemory
) raises -> Int:
    var operation = subscription.take(memory)
    var context = RunContext()
    var ready = operation.poll(context)
    assert_true(Bool(ready))
    var outcome = ready.take()
    var event = outcome^.take()
    var view = event^.take_item()
    return view.value().value().number


def replay_retain_refusal() raises:
    var hubs = PreparedMemory(8, 8192)
    var values = PreparedMemory(2, 8192, owner_limit=5)
    var subscribers = PreparedMemory(4, 8192)
    var links = PreparedMemory(2, 8192)
    var operations = PreparedMemory(16, 8192)
    var hub = PreparedPubSub[Payload](
        hubs,
        values,
        subscribers,
        links,
        BoundedQueueCapacity(1),
        PubSubOverflow.drop_oldest,
        ReplayPolicy.last(1),
        retain_current=True,
    )
    publish(hub, 41, operations)
    # The original memory handle, hub authority, history and current retain
    # four owners. This escaped view fills the actual allocation owner limit.
    var held = hub.current()
    var code = 0
    try:
        var unexpected = hub.subscribe()
        _ = unexpected^
    except error:
        assert_equal(error.code, PubSubError.memory_refused)
        if case .some(reason) = error.memory:
            code = reason.code
    assert_equal(code, MemoryError.OwnerLimit)
    assert_equal(hub.subscriber_count(), 0)
    assert_equal(subscribers.usage().active, 0)
    assert_equal(links.usage().active, 0)
    assert_equal(values.usage().active, 1)
    _ = held^
    var recovered = hub.subscribe()
    assert_equal(next(recovered, operations), 41)
    assert_true(recovered.close_now())
    _ = recovered^
    assert_equal(hub.subscriber_count(), 0)
    assert_equal(subscribers.usage().active, 0)
    assert_equal(links.usage().active, 0)
    assert_equal(values.usage().active, 1)
    _ = hub^


def main() raises:
    replay_retain_refusal()
    var memory = PreparedMemory(128, 8192)
    var replay = ReplayPolicy.last(2)
    var options = PubSubOptions(
        BoundedQueueCapacity(3), PubSubOverflow.drop_oldest, replay
    )
    var demand: PreparedPubSubDemand
    try:
        demand = PreparedPubSub[Payload].demand(
            options, PreparedPubSubCapacity(16, 2, 4, 1), True
        )
    except:
        raise Error("publication inventory demand refused")
    assert_true(demand.region_bytes > 0)
    assert_equal(demand.links_per_publication, 6)
    var hub = PreparedPubSub[Payload](
        memory,
        memory,
        memory,
        memory,
        BoundedQueueCapacity(3),
        PubSubOverflow.drop_oldest,
        replay,
    )
    publish(hub, 1, memory)
    publish(hub, 2, memory)
    publish(hub, 3, memory)
    var first = hub.subscribe()
    assert_equal(next(first, memory), 2)
    assert_equal(next(first, memory), 3)
    publish(hub, 4, memory)
    assert_equal(next(first, memory), 4)
    var second = hub.subscribe()
    assert_equal(next(second, memory), 3)
    assert_equal(next(second, memory), 4)
    assert_true(hub.shutdown_now(PubSubShutdown.drain))
    assert_true(not hub.shutdown_now(PubSubShutdown.discard))

    var current = PreparedPubSub[Payload](
        memory,
        memory,
        memory,
        memory,
        BoundedQueueCapacity(3),
        PubSubOverflow.drop_oldest,
        replay,
    )
    current.initialize_current(Payload(10))
    publish(current, 11, memory)
    var snapshot, changes = current.subscribe_current()
    assert_equal(snapshot.value().number, 11)
    # Atomic current subscriptions observe future publications without history.
    var pending = changes.take(memory)
    var context = RunContext()
    assert_true(not pending.poll(context))
    publish(current, 12, memory)
    var ready = pending.poll(context)
    var outcome = ready.take()
    var event = outcome^.take()
    var latest = event^.take_item()
    assert_equal(latest.value().value().number, 12)
    _ = changes^
    var bad = False
    try:
        _ = ReplayPolicy.last(0)
    except error:
        bad = error.code == PubSubError.invalid_replay
    assert_true(bad)
    var invalid = False
    var one = BoundedQueueCapacity(1)
    try:
        _ = PreparedPubSub[Payload](
            memory,
            memory,
            memory,
            memory,
            one,
            PubSubOverflow.drop_oldest,
            replay,
        )
    except error:
        invalid = error.code == PubSubError.invalid_replay
    assert_true(invalid)
    var lag = PubSubError.lagged_error(17)
    assert_equal(lag.code, PubSubError.lagged)
    assert_equal(lag.missed, 17)

    var capacity = PreparedPubSubCapacity(8, 1, 1, 1)
    try:
        demand = PreparedPubSub[Payload].demand(options, capacity, True)
    except:
        raise Error("prepared publication demand refused")
    var plan = MemoryPlan(
        demand.region_bytes + PreparedMemory.storage_bytes(0, 0)
    )
    var physical: PreparedPubSub[Payload]
    try:
        physical = PreparedPubSub[Payload].prepare(
            plan, options, capacity, True
        )
    except:
        raise Error("prepared publication startup refused")
    publish(physical, 21, memory)
    assert_equal(physical.current().value().number, 21)
    var only = physical.subscribe()
    assert_equal(next(only, memory), 21)
    var pending_one = only.take(memory)
    var native_context = RunContext()
    native_context._wake = _RunWake.prepare(memory)
    assert_true(not pending_one.poll(native_context))
    var refused = False
    try:
        var pending_two = only.take(memory)
        var second_ready = pending_two.poll(native_context)
        var second_outcome = second_ready.take()
        _ = second_outcome^.take()
    except error:
        refused = error.code == PubSubError.memory_refused
    assert_true(refused)
    publish(physical, 22, memory)
    var first_ready = pending_one.poll(native_context)
    assert_true(Bool(first_ready))
    _ = pending_one^
    _ = only^
