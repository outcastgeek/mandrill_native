from effect.concurrent.queue import (
    PreparedQueue,
    BoundedQueueCapacity,
    QueueError,
)
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def main() raises:
    var states = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(1, 512)
    var operations = PreparedMemory(3, 512)
    var inputs = PreparedMemory(1, 512)
    var counters = PreparedMemory(1, 512)
    var calls = counters.reserve[Int]().initialize(0).share()
    var queue = PreparedQueue[Int](states, payloads, BoundedQueueCapacity(1))
    var captured = inputs.reserve[Int]().initialize(42)
    var counted = calls.try_clone()

    def factory() {var captured^, var counted^} -> Int:
        counted._unsafe_mut_pointer()[] += 1
        return captured.value()

    var offer = queue.offer_with(factory^, operations)
    assert_equal(calls.value(), 0)
    assert_equal(inputs.usage().active, 1)
    var context = RunContext()
    assert_true(Bool(offer.poll(context)))
    assert_true(not offer.poll(context))
    assert_equal(calls.value(), 1)
    assert_equal(inputs.usage().active, 0)
    var ready = queue.try_take_now()
    var item = ready.take()
    var visits = 0

    def inspect(value: Int) {mut visits} -> Int:
        visits += 1
        return value + 1

    assert_equal(item.with_value[Int](inspect), 43)
    assert_equal(visits, 1)
    assert_equal(item^.into_inner(), 42)
    var closed_input = inputs.reserve[Int]().initialize(7)
    var closed_counter = calls.try_clone()

    def cold_factory() {var closed_input^, var closed_counter^} -> Int:
        closed_counter._unsafe_mut_pointer()[] += 1
        return closed_input.value()

    var closed_offer = queue.offer_with(cold_factory^, operations)
    queue.shutdown_now(.discard)
    var closed_ready = closed_offer.poll(context)
    var closed = closed_ready.take()
    var code = 0
    try:
        _ = closed^.take()
    except error:
        code = error.code
    assert_equal(code, QueueError.shutdown)
    assert_equal(calls.value(), 1)
    assert_equal(inputs.usage().active, 0)
    assert_equal(payloads.usage().active, 0)
    _ = context^
    assert_equal(operations.usage().active, 0)
    print(
        "move-only owned factory stays cold; synchronous borrowed inspection"
        " remains valid"
    )
