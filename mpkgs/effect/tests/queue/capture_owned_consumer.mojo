from effect.concurrent.queue import PreparedQueue, BoundedQueueCapacity
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def main() raises:
    var states = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(1, 512)
    var operations = PreparedMemory(3, 512)
    var queue = PreparedQueue[Int](states, payloads, BoundedQueueCapacity(1))
    var source = 41

    def factory() {var source} -> Int:
        return source + 1

    var offer = queue.offer_with(factory, operations)
    var context = RunContext()
    assert_true(Bool(offer.poll(context)))
    var ready = queue.try_take_now()
    assert_equal(ready.take().into_inner(), 42)
