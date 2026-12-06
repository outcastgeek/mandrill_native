from effect.concurrent.queue import PreparedQueue, QueueCapacity, QueueError
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def rendezvous() raises:
    var states = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(3, 512)
    var operations = PreparedMemory(7, 512)
    var queue = PreparedQueue[Int](states, payloads, QueueCapacity.rendezvous)
    var context = RunContext()
    assert_true(not queue.try_take_now())
    var first = queue.offer_value(7, operations)
    var second = queue.offer_value(9, operations)
    assert_true(not first.poll(context))
    assert_true(not second.poll(context))
    assert_equal(queue.size_now(), 0)
    var taker = queue.take(operations)
    var ready = taker.poll(context)
    var result = ready.take()
    var item = result^.take()
    assert_equal(item^.into_inner(), 7)
    assert_true(Bool(first.poll(context)))
    assert_true(not second.poll(context))
    var another = queue.take(operations)
    var another_ready = another.poll(context)
    var another_result = another_ready.take()
    var another_item = another_result^.take()
    assert_equal(another_item^.into_inner(), 9)
    assert_true(Bool(second.poll(context)))
    assert_equal(queue.size_now(), 0)
    assert_equal(payloads.usage().active, 0)
    var consumer_first = queue.take(operations)
    assert_true(not consumer_first.poll(context))
    var producer = queue.offer_value(13, operations)
    assert_true(Bool(producer.poll(context)))
    var consumer_ready = consumer_first.poll(context)
    var consumer_result = consumer_ready.take()
    var consumer_item = consumer_result^.take()
    assert_equal(consumer_item^.into_inner(), 13)
    assert_equal(payloads.usage().active, 0)
    # The context is reused below and retains its cancellation root.
    assert_equal(operations.usage().active, 1)
    var immediate = queue.offer_value(17, operations)
    assert_true(not immediate.poll(context))
    var immediate_ready = queue.try_take_now()
    assert_equal(immediate_ready.take().into_inner(), 17)
    assert_true(Bool(immediate.poll(context)))
    print(
        "rendezvous has no buffered slots; FIFO producer-first and"
        " consumer-first transfer passed"
    )


def unbounded() raises:
    var states = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(2, 512)
    var operations = PreparedMemory(5, 512)
    var queue = PreparedQueue[Int](states, payloads, QueueCapacity.unbounded)
    var context = RunContext()
    var first = queue.offer_value(7, operations)
    var second = queue.offer_value(9, operations)
    assert_true(Bool(first.poll(context)))
    assert_true(Bool(second.poll(context)))
    assert_equal(queue.size_now(), 2)
    var code = 0
    var memory_code = 0
    try:
        _ = queue.offer_value(13, operations)
    except error:
        code = error.code
        if case .some(reason) = error.memory:
            memory_code = reason.code
    assert_equal(code, QueueError.memory_refused)
    assert_equal(memory_code, MemoryError.NoSlot)
    var ready = queue.try_take_now()
    assert_equal(ready.take().into_inner(), 7)
    var recovered = queue.offer_value(13, operations)
    assert_true(Bool(recovered.poll(context)))
    var next = queue.try_take_now()
    assert_equal(next.take().into_inner(), 9)
    var last = queue.try_take_now()
    assert_equal(last.take().into_inner(), 13)
    assert_equal(payloads.usage().active, 0)
    assert_equal(queue.size_now(), 0)
    print(
        "logical unbounded capacity obeys actual physical R refusal and"
        " recovery passed"
    )


def main() raises:
    rendezvous()
    unbounded()
    assert_true(not QueueCapacity.from_limit(None).limit())
    assert_equal(QueueCapacity.from_limit(0).limit().or_else(-1), 0)
    assert_equal(QueueCapacity.from_limit(2).limit().or_else(-1), 2)
    var invalid = 0
    try:
        _ = QueueCapacity.from_limit(-1)
    except error:
        invalid = error.code
    assert_equal(invalid, QueueError.invalid_capacity)
