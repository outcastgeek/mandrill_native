from effect.concurrent.queue import (
    PreparedQueue,
    BoundedQueueCapacity,
    QueueError,
    PreparedQueueCapturedOffer,
    PreparedQueueTryCapturedOffer,
)
from effect.core.outcome import (
    Defect,
    FailureReason,
    Refusal,
    ProviderFailure,
    Finalization,
)
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.runtime.poll import RunContext, PendingOperation
from effect.runtime.wake import _RunWake
from captured_refusal import Factory
from std.testing import assert_equal, assert_true, assert_false


@fieldwise_init
struct Failing(def() raises Defect -> Int):
    var calls: SharedSlot[Int]

    def __call__(self) raises Defect -> Int:
        # SAFETY: the fixture invokes its owned counter serially.
        self.calls._unsafe_mut_pointer()[] += 1
        raise Defect(73, "typed factory failure")


def admitted_native[
    F: def() -> Int
](
    queue: PreparedQueue[Int], var factory: F, operations: PreparedMemory
) raises -> PreparedQueueCapturedOffer[Int, F]:
    try:
        return queue.offer_native(factory^, operations)
    except rejection:
        var error, returned = rejection^.into_parts()
        _ = returned^
        raise Error("unexpected native offer refusal: ", error.code)


def admitted_try[
    F: def() raises Defect -> Int
](
    queue: PreparedQueue[Int],
    mut context: RunContext,
    var factory: F,
    operations: PreparedMemory,
) raises -> PreparedQueueTryCapturedOffer[Int, F]:
    try:
        return queue.offer_try_with_context(context, factory^, operations)
    except rejection:
        var error, returned = rejection^.into_parts()
        _ = returned^
        raise Error("unexpected contextual offer refusal: ", error.code)


@fieldwise_init
struct FallibleValue(def() raises Defect -> Int):
    var calls: SharedSlot[Int]

    def __call__(self) raises Defect -> Int:
        self.calls._unsafe_mut_pointer()[] += 1
        return 42


def queue_refusal(var error: QueueError) -> Int:
    if error.memory:
        return error.memory.value().code
    return -1


def unexpected_expected(error: QueueError) -> Int:
    return -1


def read_refusal(error: Refusal) -> Int:
    return error.code


def unexpected_interrupt() -> Int:
    return -2


def unexpected_provider(error: ProviderFailure) -> Int:
    return -3


def unexpected_defect(error: Defect) -> Int:
    return -4


def unexpected_finalization(error: Finalization[QueueError]) -> Int:
    return -5


def full_refusal(var reason: FailureReason[QueueError]) -> Int:
    return reason.visit[Int](
        unexpected_expected,
        read_refusal,
        unexpected_interrupt,
        unexpected_provider,
        unexpected_defect,
        unexpected_finalization,
    )


def verify_late_bind[
    Op: PendingOperation, code: def(var Op.E) thin -> Int
](
    var operation: Op,
    queue: PreparedQueue[Int],
    payloads: PreparedMemory,
    calls: SharedSlot[Int],
) raises:
    var initial = RunContext()
    assert_false(Bool(operation.poll(initial)))
    assert_equal(calls.value(), 1)
    assert_equal(payloads.usage().active, 2)
    # A real owner limit refuses a newly requested wake alias on a later poll.
    # The first manual poll had no wake, so this exercises late binding.
    var wake_memory = PreparedMemory(1, 1024, owner_limit=2)
    var later = RunContext()
    later._wake = _RunWake.prepare(wake_memory)
    var terminal = operation.poll(later)
    var outcome = terminal.take()
    var observed_code = 0
    try:
        _ = outcome^.take()
    except error:
        observed_code = code(error^)
    assert_equal(observed_code, MemoryError.OwnerLimit)
    _ = wake_memory^
    assert_equal(payloads.usage().active, 1)
    assert_false(Bool(operation.poll(later)))
    # Keep the terminal operation owner alive while touching the queue again.
    # Its failed producer must already be unlinked, rather than left dangling.
    var buffered = queue.try_take_now()
    assert_equal(buffered.take().into_inner(), 9)
    assert_false(Bool(queue.try_take_now()))
    assert_equal(payloads.usage().active, 0)
    _ = operation^


def late_bind_refusal[fallible: Bool]() raises:
    var counters = PreparedMemory(1, 512)
    var calls = counters.reserve[Int]().initialize(0).share()
    var states = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(2, 512)
    var operations = PreparedMemory(32, 1024)
    var queue = PreparedQueue[Int](states, payloads, BoundedQueueCapacity(1))
    var context = RunContext()
    var first = queue.offer_value(9, operations)
    assert_true(Bool(first.poll(context)))
    comptime if fallible:
        var operation = admitted_try(
            queue, context, FallibleValue(calls.try_clone()), operations
        )
        verify_late_bind[type_of(operation), full_refusal](
            operation^, queue, payloads, calls
        )
    else:
        var inputs = PreparedMemory(1, 512)
        var operation = admitted_native(
            queue,
            Factory(inputs.reserve[Int]().initialize(42), calls.try_clone()),
            operations,
        )
        verify_late_bind[type_of(operation), queue_refusal](
            operation^, queue, payloads, calls
        )


def main() raises:
    var counters = PreparedMemory(1, 512)
    var calls = counters.reserve[Int]().initialize(0).share()
    var inputs = PreparedMemory(1, 512)
    var states = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(1, 512)
    var operations = PreparedMemory(16, 1024)
    var empty = PreparedMemory(0, 512)
    var queue = PreparedQueue[Int](states, payloads, BoundedQueueCapacity(1))
    var recovered: Optional[Factory] = None
    var rejected_factory = Factory(
        inputs.reserve[Int]().initialize(42), calls.try_clone()
    )
    try:
        var unexpected = queue.offer_native(rejected_factory^, empty)
        _ = unexpected^
    except rejection:
        var error, factory = rejection^.into_parts()
        assert_equal(error.code, QueueError.memory_refused)
        recovered = factory^
    assert_true(Bool(recovered))
    assert_equal(calls.value(), 0)
    assert_equal(inputs.usage().active, 1)
    assert_equal(payloads.usage().active, 0)
    var retried = admitted_native(queue, recovered.take(), operations)
    var context = RunContext()
    var delivered = retried.poll(context)
    assert_true(delivered.take().is_success())
    assert_false(Bool(retried.poll(context)))
    assert_equal(calls.value(), 1)
    assert_equal(inputs.usage().active, 0)
    var item = queue.try_take_now()
    assert_equal(item.take().into_inner(), 42)

    var failing = admitted_try(
        queue, context, Failing(calls.try_clone()), operations
    )
    assert_equal(calls.value(), 1)
    var ready = failing.poll(context)
    var outcome = ready.take()
    var defect_code = 0
    try:
        _ = outcome^.take()
    except reason:
        try:
            var defect = reason^.take_defect()
            defect_code = defect.code
        except other:
            _ = other^
            raise Error("factory failure lost its defect channel")
    assert_equal(defect_code, 73)
    assert_equal(calls.value(), 2)
    assert_false(Bool(failing.poll(context)))
    assert_equal(queue.size_now(), 0)
    assert_equal(payloads.usage().active, 0)

    var cancelled_context = RunContext()
    cancelled_context.request_cancel()
    var cancelled = admitted_try(
        queue, cancelled_context, Failing(calls.try_clone()), operations
    )
    var fresh = RunContext()
    var cancellation = cancelled.poll(fresh)
    var cancelled_outcome = cancellation.take()
    var interrupted = False
    try:
        _ = cancelled_outcome^.take()
    except reason:
        interrupted = reason.is_interrupted()
    assert_true(interrupted)
    assert_equal(calls.value(), 2)
    assert_equal(payloads.usage().active, 0)
    late_bind_refusal[False]()
    late_bind_refusal[True]()
