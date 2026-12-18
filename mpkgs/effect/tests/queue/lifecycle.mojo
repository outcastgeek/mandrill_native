from effect.core.capture import UnsafeAuditedCapture
from effect.concurrent.queue import (
    PreparedQueue,
    PreparedQueueItem,
    BoundedQueueCapacity,
    QueueError,
)
from effect.memory.storage import PreparedMemory, MemoryError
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


def main() raises:
    var drops = 0
    var counter = Pointer[Int, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=drops))
    )
    var state = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(1, 512)
    var operations = PreparedMemory(3, 512)
    var queue = PreparedQueue[Token](state, payloads, BoundedQueueCapacity(1))
    var context = RunContext()
    var offered = queue.offer_value(Token(counter, 7), operations)
    assert_true(Bool(offered.poll(context)))
    var ready = queue.try_take_now()
    var held = ready.take()
    assert_equal(held.value().value, 7)
    assert_equal(payloads.usage().active, 1)
    var code = 0
    var refusal = 0
    try:
        _ = queue.offer_value(Token(counter, 9), operations)
    except error:
        code = error.code
        if case .some(reason) = error.memory:
            refusal = reason.code
    assert_equal(code, QueueError.memory_refused)
    assert_equal(refusal, MemoryError.NoSlot)
    assert_equal(drops, 1)
    _ = held^
    assert_equal(drops, 2)
    assert_equal(payloads.usage().active, 0)
    var retry = queue.offer_value(Token(counter, 13), operations)
    assert_true(Bool(retry.poll(context)))
    var retried = queue.try_take_now()
    var item = retried.take()
    var value = item^.into_inner()
    assert_equal(value.value, 13)
    assert_equal(payloads.usage().active, 0)
    _ = value^
    assert_equal(drops, 3)
    print(
        "physical payload exhaustion, escaped ownership, move-only drop and"
        " retry passed"
    )

    var empty_records = PreparedMemory(0, 512)
    code = 0
    try:
        _ = queue.offer_value(Token(counter, 17), empty_records)
    except error:
        code = error.code
    assert_equal(code, QueueError.memory_refused)
    assert_equal(payloads.usage().active, 0)
    assert_equal(drops, 4)
    var pending = queue.take(operations)
    assert_true(not pending.poll(context))
    var cancellation = RunContext()
    cancellation.request_cancel()
    var cancelled = pending.poll(cancellation)
    var outcome = cancelled.take()
    code = 0
    try:
        _ = outcome^.take()
    except error:
        code = error.code
    assert_equal(code, QueueError.interrupted)
    assert_true(not pending.poll(cancellation))
    _ = context^
    _ = cancellation^
    assert_equal(operations.usage().active, 0)
    print("operation admission rollback and cancelled take withdrawal passed")
