from std.testing import assert_equal, assert_true
from effect.concurrent.pub_sub_buffer import _SubscriberBuffer
from effect.concurrent.pub_sub_value import PubSubValue
from effect.memory.storage import PreparedMemory, MemoryError


def value(memory: PreparedMemory, number: Int) raises -> PubSubValue[Int]:
    return PubSubValue[Int](memory.reserve[Int]().initialize(number).share())


def take(mut buffer: _SubscriberBuffer[Int]) raises -> Int:
    guard case .some(var item) = buffer.try_take_now() else:
        raise Error("expected buffered owner")
    var owner = item^.into_inner()
    return owner.value()


def main() raises:
    var slots = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(4, 1024)
    var buffer = _SubscriberBuffer[Int](slots, 2)
    var admitted_attempts = slots.usage().attempts
    assert_equal(slots.usage().active, 1)
    assert_true(not buffer.try_push(value(payloads, 1)))
    assert_true(not buffer.put(value(payloads, 2)))
    var rejected = buffer.try_push(value(payloads, 3))
    assert_equal(rejected.value().value(), 3)
    assert_equal(buffer.size_now(), 2)
    assert_equal(take(buffer), 1)
    assert_true(not buffer.try_push(rejected.take()))
    var retired = buffer.try_replace_oldest_now(value(payloads, 4))
    assert_equal(retired.value().value(), 2)
    _ = retired^
    assert_equal(take(buffer), 3)
    assert_equal(take(buffer), 4)
    assert_equal(buffer.size_now(), 0)
    assert_equal(payloads.usage().active, 0)

    assert_true(not buffer.try_push(value(payloads, 5)))
    buffer.shutdown_ordinary_now(.drain)
    var after_close = buffer.put(value(payloads, 6))
    assert_equal(after_close.value().value(), 6)
    _ = after_close^
    assert_equal(take(buffer), 5)
    assert_true(not buffer.try_take_now())
    assert_equal(payloads.usage().active, 0)
    assert_equal(slots.usage().attempts, admitted_attempts)

    var discard_slots = PreparedMemory(1, 1024)
    var discard = _SubscriberBuffer[Int](discard_slots, 2)
    assert_true(not discard.put(value(payloads, 7)))
    assert_true(not discard.put(value(payloads, 8)))
    discard.shutdown_ordinary_now(.discard)
    assert_equal(discard.size_now(), 0)
    assert_equal(payloads.usage().active, 0)

    var detach_slots = PreparedMemory(1, 1024)
    var live = _SubscriberBuffer[Int](detach_slots, 2)
    assert_true(not live.put(value(payloads, 9)))
    assert_true(not live.put(value(payloads, 10)))
    assert_equal(take(live), 9)
    assert_true(not live.put(value(payloads, 11)))
    var before_detach = detach_slots.usage().attempts
    var detached = live.detach_discard()
    assert_equal(live.capacity(), 0)
    assert_equal(live.size_now(), 0)
    assert_equal(detached.size_now(), 2)
    assert_equal(detach_slots.usage().active, 1)
    assert_equal(payloads.usage().active, 2)
    assert_equal(detach_slots.usage().attempts, before_detach)
    var after_detach = live.put(value(payloads, 12))
    assert_equal(after_detach.value().value(), 12)
    _ = after_detach^
    assert_equal(take(detached), 10)
    assert_equal(payloads.usage().active, 1)
    # The returned owner retains both backing and the unobserved payload 11.
    _ = detached^
    assert_equal(payloads.usage().active, 0)
    assert_equal(detach_slots.usage().active, 0)
    assert_equal(detach_slots.usage().attempts, before_detach)

    var empty = PreparedMemory(0, 1024)
    var code = 0
    try:
        _ = _SubscriberBuffer[Int](empty, 1)
    except error:
        code = error.code
    assert_equal(code, MemoryError.NoSlot)
