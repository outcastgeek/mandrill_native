from effect.core.capture import UnsafeAuditedCapture
from effect.concurrent.queue import (
    PreparedQueue,
    BoundedQueueCapacity,
    QueueError,
)
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


@fieldwise_init
struct Token(Movable, UnsafeAuditedCapture):
    @staticmethod
    def audit_capture():
        # Unsafe test instrumentation: this fixture keeps the stack counter
        # live until every stored token and escaped view has retired.
        pass

    var drops: Pointer[Int, MutUnsafeUntrackedOrigin]
    var value: Int

    def __deinit__(deinit self):
        self.drops[] += 1


def abandon_offer(
    queue: PreparedQueue[Token],
    operations: PreparedMemory,
    counter: Pointer[Int, MutUnsafeUntrackedOrigin],
) raises:
    var context = RunContext()
    var pending = queue.offer_value(Token(counter, 9), operations)
    assert_true(not pending.poll(context))


def abandon_take(
    queue: PreparedQueue[Token], operations: PreparedMemory
) raises:
    var context = RunContext()
    var pending = queue.take(operations)
    assert_true(not pending.poll(context))


def main() raises:
    var drops = 0
    var counter = Pointer[Int, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=drops))
    )
    var states = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(4, 512)
    var operations = PreparedMemory(4, 512)
    var queue = PreparedQueue[Token](states, payloads, BoundedQueueCapacity(1))
    var context = RunContext()
    var first = queue.offer_value(Token(counter, 7), operations)
    assert_true(Bool(first.poll(context)))
    abandon_offer(queue, operations, counter)
    assert_equal(drops, 1)
    assert_equal(payloads.usage().active, 1)
    # The parent context remains live for after_withdrawal below.
    assert_equal(operations.usage().active, 1)
    var ready = queue.try_take_now()
    var item = ready.take()
    assert_equal(item.value().value, 7)
    _ = item^
    assert_equal(drops, 2)
    abandon_take(queue, operations)
    var after_withdrawal = queue.offer_value(Token(counter, 13), operations)
    assert_true(Bool(after_withdrawal.poll(context)))
    assert_equal(queue.size_now(), 1)
    queue.shutdown_now(.discard)
    assert_equal(drops, 3)
    assert_equal(payloads.usage().active, 0)
    print(
        "abandoned offer/take unlinks only uncommitted entries; Discard drops"
        " once passed"
    )
