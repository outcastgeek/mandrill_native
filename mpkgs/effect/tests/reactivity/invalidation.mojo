from std.collections import Array
from std.testing import assert_equal, assert_true, assert_false
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    KeySegment,
    OwnedKeySegments,
    StableKey,
)
from effect.reactivity import (
    InvalidationKey,
    InvalidationKeys,
    PreparedInvalidationRegistry,
    PreparedInvalidationCapacity,
    PreparedInvalidationError,
    PreparedInvalidationBatch,
)
from effect.memory.storage import PreparedMemory, MemoryPlan
from effect.memory.buffer import PreparedValues
from effect.concurrent.queue import BoundedQueueCapacity
from effect.concurrent.pub_sub import (
    PreparedPubSubCapacity,
    PubSubOverflow,
    ReplayPolicy,
)
from effect.runtime.poll import RunContext


struct App(KeyDomain):
    comptime TAG = "app"


def key(memory: PreparedMemory, value: UInt64) raises -> InvalidationKey:
    var text: Array[UInt8, 2] = [110, 115]
    var namespace = KeyNamespace[App](Span(text).as_imm(), memory)
    var segments = OwnedKeySegments[1]([KeySegment.unsigned(value)])
    return InvalidationKey.from_stable(
        StableKey[App].new(namespace, segments, memory)
    )


def declared_prepared_inventory() raises:
    var delivery = PreparedPubSubCapacity(4, 2, 2, 1)
    var capacity = PreparedInvalidationCapacity(
        2,
        3,
        256,
        delivery,
        BoundedQueueCapacity(2),
        PubSubOverflow.drop_oldest,
        ReplayPolicy.last(1),
    )
    var demand = capacity.storage_bytes()
    var plan = MemoryPlan(demand + PreparedMemory.storage_bytes(0, 0))
    var registry = PreparedInvalidationRegistry.prepare(plan, capacity)
    var memory = PreparedMemory(12, 512)
    var one = key(memory, 1)
    var keys = PreparedValues[InvalidationKey](memory, 1)
    keys.append(one^)
    _ = registry.invalidate(keys.as_span())
    var subscriber = registry.subscribe()
    var take = subscriber.take(PreparedMemory(2, 1024))
    var context = RunContext()
    var replay = take.poll(context)
    assert_true(Bool(replay))
    var event = replay.take().take()
    var batch = event^.take_item()
    assert_equal(batch.value().value().revision, UInt64(1))
    assert_equal(batch.value().value().keys.size(), 1)
    _ = subscriber^
    _ = registry^


def main() raises:
    declared_prepared_inventory()
    var key_memory = PreparedMemory(12, 512)
    var one = key(key_memory, 1)
    var two = key(key_memory, 2)
    var three = key(key_memory, 3)
    var inputs = PreparedMemory(4, 512)
    var keys = PreparedValues[InvalidationKey](inputs, 3)
    keys.append(two.try_clone())
    keys.append(one.try_clone())
    keys.append(two.try_clone())
    var control = PreparedMemory(1, 1024)
    var records = PreparedMemory(2, 1024)
    var batches = PreparedMemory(12, 1024)
    var hubs = PreparedMemory(1, 2048)
    var payloads = PreparedMemory(3, 1024)
    var subscribers = PreparedMemory(4, 2048)
    var links = PreparedMemory(4, 512)
    var operations = PreparedMemory(16, 2048)
    var listeners = PreparedMemory(1, 1024)
    var registry = PreparedInvalidationRegistry.prepare(
        control,
        records,
        batches,
        hubs,
        payloads,
        subscribers,
        links,
        operations,
        PreparedInvalidationCapacity(2, 3, 256),
        BoundedQueueCapacity(1),
    )
    var subscription = registry.subscribe()
    var selected = InvalidationKeys.prepare(
        keys.as_span().as_imm(), batches, 3, 256
    )
    assert_equal(selected.size(), 2)
    assert_true(selected._unsafe_key(0).equals(one))
    assert_true(selected._unsafe_key(1).equals(two))
    assert_false(Bool(registry.revision_of(selected)))
    var empty = PreparedValues[InvalidationKey](inputs, 0)
    assert_false(Bool(registry.invalidate(empty.as_span().as_imm())))
    var first = registry.invalidate(keys.as_span().as_imm())
    assert_equal(first.take().delivered, 1)
    assert_equal(registry.revision_of(selected).or_else(UInt64(0)), 1)
    var second = registry.invalidate(keys.as_span().as_imm())
    assert_equal(second.take().dropped, 1)
    assert_equal(registry.revision_of(selected).or_else(UInt64(0)), 2)
    var context = RunContext()
    var missed = subscription.take(listeners)
    var lag = missed.poll(context)
    assert_equal(lag.take().take().missed(), 1)
    var incoming = subscription.take(listeners)
    var polled = incoming.poll(context)
    var event = polled.take().take()
    var item = event^.take_item()
    var batch = item.take()
    assert_equal(batch.value().revision, 2)
    assert_equal(batch.value().keys.size(), 2)
    _ = batch^
    var extra = PreparedValues[InvalidationKey](inputs, 1)
    extra.append(three.try_clone())
    var code = 0
    try:
        _ = registry.invalidate(extra.as_span().as_imm())
    except error:
        code = error.code()
    assert_equal(code, PreparedInvalidationError.Memory)
    assert_equal(registry.revision_of(selected).or_else(UInt64(0)), 2)
    assert_true(subscription.close_now())
    assert_equal(operations.usage().active, 0)
    _ = registry^
    _ = selected^
    _ = keys^
    _ = extra^
    _ = one^
    _ = two^
    _ = three^
    assert_equal(control.usage().active, 0)
    assert_equal(records.usage().active, 0)
    assert_equal(batches.usage().active, 0)
    assert_equal(key_memory.usage().active, 0)
    print(
        "invalidation: canonical sorted dedup keys, atomic revisions,"
        " nonblocking lag and pre-mutation capacity refusal passed"
    )
