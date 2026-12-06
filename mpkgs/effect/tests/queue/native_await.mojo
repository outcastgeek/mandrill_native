"""Native rendezvous await uses admitted queue readiness, with no polling loop."""
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal
from effect.concurrent.queue import (
    PreparedQueue,
    PreparedQueueOffer,
    PreparedQueueTake,
    PreparedQueueItem,
    QueueCapacity,
    QueueError,
)
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory


__async def offered(
    mut operation: PreparedQueueOffer[Int], memory: PreparedMemory
) raises -> Outcome[NoneType, QueueError]:
    return __await operation.await_in(memory)


__async def taken(
    mut operation: PreparedQueueTake[Int], memory: PreparedMemory
) raises -> Outcome[PreparedQueueItem[Int], QueueError]:
    return __await operation.await_in(memory)


def main() raises:
    var state = PreparedMemory(1, 2048)
    var payloads = PreparedMemory(1, 1024)
    # Two waiter/notice pairs plus two cancellation/forwarding pairs.
    var operations = PreparedMemory(8, 2048)
    var readiness = PreparedMemory(2, 2048)
    var empty = PreparedMemory(0, 2048)
    var queue: PreparedQueue[Int]
    var offer: PreparedQueueOffer[Int]
    var take: PreparedQueueTake[Int]
    try:
        queue = PreparedQueue[Int](state, payloads, QueueCapacity.rendezvous)
        offer = queue.offer_value(41, operations)
        take = queue.take(operations)
    except error:
        raise Error("unexpected queue preparation refusal", error.code)

    # Real readiness exhaustion precedes the first operation poll; the same
    # offered value remains available for the subsequent funded rendezvous.
    var denied = create_raising_task(offered(offer, empty))
    var refused = denied^.wait()
    var refusal_code = 0
    try:
        _ = refused^.take()
    except error:
        refusal_code = error.code
    assert_equal(refusal_code, QueueError.memory_refused)
    assert_equal(queue.size_now(), 0)
    assert_equal(readiness.usage().active, 0)

    # Rendezvous has no buffer. Whichever native task starts first suspends;
    # its peer must notify the registered channel to complete both joins.
    var consumer = create_raising_task(taken(take, readiness))
    var producer = create_raising_task(offered(offer, readiness))
    var sent: Optional[Outcome[NoneType, QueueError]] = None
    var native_failure: Optional[Error] = None
    try:
        sent = producer^.wait()
    except error:
        native_failure = error^
    var received = consumer^.wait()
    if native_failure:
        raise native_failure.take()
    var confirmed = sent.take()
    _ = confirmed^.take()
    assert_equal(received^.take().into_inner(), 41)
    assert_equal(queue.size_now(), 0)
    assert_equal(payloads.usage().active, 0)
    assert_equal(operations.usage().active, 0)
    assert_equal(readiness.usage().active, 0)
