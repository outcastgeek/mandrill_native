from effect.concurrent.queue import (
    QueueError,
    QueueReasonOperation,
    PreparedQueueTake,
)
from effect.core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    LibraryDefect,
    Finalization,
)
from effect.runtime.poll import RunContext
from effect_consumer import Environment
from std.testing import assert_equal


def expected(error: QueueError) -> Int:
    return error.code


def refused(reason: Refusal) -> Int:
    return reason.code + 1000


def interrupted() -> Int:
    return 2000


def provider(reason: ProviderFailure) -> Int:
    return 3000 + reason.code


def defect(reason: Defect) -> Int:
    return 4000 + reason.code


def finalized(reason: Finalization[QueueError]) -> Int:
    return 5000


def code[
    A: Movable & Deinitable
](var result: Outcome[A, FailureReason[QueueError]]) -> Int:
    try:
        _ = result^.take()
        return 0
    except reason:
        return reason.visit[Int](
            expected, refused, interrupted, provider, defect, finalized
        )


def main() raises:
    var context = RunContext()
    var unfunded = Environment(operations=0)
    var admission: Optional[QueueError] = None
    try:
        _ = unfunded.queue().take(unfunded.queue_operations())
    except error:
        admission = error^
    if not admission:
        raise Error("unexpected queue admission")
    var refused_operation = QueueReasonOperation[PreparedQueueTake[Int]](
        admission.take()
    )
    var refusal = refused_operation.poll(context)
    assert_equal(code(refusal.take()), 1003)

    var env = Environment()
    var operation = env.queue().take(env.queue_operations())
    var waiting = QueueReasonOperation[PreparedQueueTake[Int]](operation^)
    waiting.request_interrupt()
    var cancellation = waiting.poll(context)
    assert_equal(code(cancellation.take()), 2000)
    assert_equal(context.interrupted(), False)
    assert_equal(
        code(
            Outcome[NoneType, FailureReason[QueueError]].failure(
                waiting.driver_lost()
            )
        ),
        4000 + LibraryDefect.RunDriverDropped.code(),
    )
    env.queue().shutdown_now(.drain)
    var closed_operation = env.queue().take(env.queue_operations())
    var closed = QueueReasonOperation[PreparedQueueTake[Int]](closed_operation^)
    var fresh = RunContext()
    var shutdown = closed.poll(fresh)
    assert_equal(code(shutdown.take()), QueueError.shutdown)
    print(
        "raw queue admission, interruption, driver loss and expected shutdown"
        " channels passed"
    )
