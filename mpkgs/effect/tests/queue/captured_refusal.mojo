from effect.concurrent.queue import (
    PreparedQueue,
    BoundedQueueCapacity,
    QueueError,
)
from effect.memory.storage import PreparedMemory, SlotLease, SharedSlot
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


@fieldwise_init
struct Factory(def() -> Int):
    var input: SlotLease[Int]
    var counted: SharedSlot[Int]

    def __call__(self) -> Int:
        self.counted._unsafe_mut_pointer()[] += 1
        return self.input.value()


def main() raises:
    var counters = PreparedMemory(1, 512)
    var calls = counters.reserve[Int]().initialize(0).share()
    var inputs = PreparedMemory(1, 512)
    var states = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(1, 512)
    var operations = PreparedMemory(3, 512)
    var empty = PreparedMemory(0, 512)
    var queue = PreparedQueue[Int](states, payloads, BoundedQueueCapacity(1))
    var code = 0
    var rejected_factory = Factory(
        inputs.reserve[Int]().initialize(42), calls.try_clone()
    )
    try:
        _ = queue.offer_with(rejected_factory^, empty)
    except error:
        code = error.code
    assert_equal(code, QueueError.memory_refused)
    assert_equal(calls.value(), 0)
    assert_equal(inputs.usage().active, 0)
    assert_equal(payloads.usage().active, 0)
    var cancelled = queue.offer_with(
        Factory(inputs.reserve[Int]().initialize(42), calls.try_clone()),
        operations,
    )
    var context = RunContext()
    context.request_cancel()
    var ready = cancelled.poll(context)
    var outcome = ready.take()
    code = 0
    try:
        _ = outcome^.take()
    except error:
        code = error.code
    assert_equal(code, QueueError.interrupted)
    assert_equal(calls.value(), 0)
    assert_equal(inputs.usage().active, 0)
    assert_equal(payloads.usage().active, 0)
    var fresh = RunContext()
    var offer = queue.offer_with(
        Factory(inputs.reserve[Int]().initialize(42), calls.try_clone()),
        operations,
    )
    assert_true(Bool(offer.poll(fresh)))
    assert_equal(calls.value(), 1)
    var item = queue.try_take_now()
    assert_equal(item.take().into_inner(), 42)
    assert_equal(inputs.usage().active, 0)
    print(
        "owned captured factory skips work on physical refusal/cancellation and"
        " releases input once"
    )
