from std.testing import assert_equal, assert_true
from effect.concurrent.queue import (
    PreparedQueue,
    QueueCapacity,
    BoundedQueueCapacity,
    QueueError,
    PreparedQueueCapturedOffer,
)
from effect.concurrent.queue.capacity import PreparedQueueCapacity
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError
from effect.runtime.cancellation import Cancellation, PreparedCancellationBank
from effect.runtime.poll import RunContext


def context(bank: PreparedCancellationBank) raises MemoryError -> RunContext:
    var selected = RunContext()
    selected._root_cancellations = bank.try_clone()
    return selected^


def admitted[
    F: def() -> Int
](
    queue: PreparedQueue[Int],
    mut selected: RunContext,
    var factory: F,
    controls: PreparedMemory,
) raises -> PreparedQueueCapturedOffer[Int, F]:
    try:
        return queue.offer_with_context(selected, factory^, controls)
    except rejection:
        var error, returned = rejection^.into_parts()
        _ = returned^
        raise Error("unexpected context offer refusal: ", error.code)


def cancelled_taker() raises:
    var plan = MemoryPlan(256 * 1024)
    var bank = PreparedCancellationBank.prepare_detached(plan, 3, 0)
    var states = PreparedMemory(1, 4096)
    var payloads = PreparedMemory(4, 4096)
    var controls = PreparedMemory(12, 4096)
    var queue = PreparedQueue[Int](states, payloads, QueueCapacity.rendezvous)
    var first_context = context(bank)
    var offer_context = context(bank)
    var next_context = context(bank)
    var first = queue.take(controls)
    assert_true(not first.poll(first_context))
    first_context.request_cancel()
    var offer = queue.offer_value(17, controls)
    # A peer must observe the retained token before committing to this taker.
    assert_true(not offer.poll(offer_context))
    var first_ready = first.poll(first_context)
    var interrupted = first_ready.take()
    var code = 0
    try:
        _ = interrupted^.take()
    except error:
        code = error.code
    assert_equal(code, QueueError.interrupted)
    var next = queue.take(controls)
    var next_ready = next.poll(next_context)
    var accepted = next_ready.take()
    assert_equal(accepted^.take().into_inner(), 17)
    var offer_ready = offer.poll(offer_context)
    var sent = offer_ready.take()
    _ = sent^.take()
    assert_equal(payloads.usage().active, 0)
    assert_equal(controls.usage().active, 0)


def cancelled_offer() raises:
    var plan = MemoryPlan(256 * 1024)
    var bank = PreparedCancellationBank.prepare_detached(plan, 3, 0)
    var states = PreparedMemory(1, 4096)
    var payloads = PreparedMemory(4, 4096)
    var controls = PreparedMemory(12, 4096)
    var queue = PreparedQueue[Int](states, payloads, QueueCapacity.rendezvous)
    var first_context = context(bank)
    var take_context = context(bank)
    var next_context = context(bank)
    var first = queue.offer_value(13, controls)
    assert_true(not first.poll(first_context))
    first_context.request_cancel()
    var take = queue.take(controls)
    assert_true(not take.poll(take_context))
    var first_ready = first.poll(first_context)
    var interrupted = first_ready.take()
    var code = 0
    try:
        _ = interrupted^.take()
    except error:
        code = error.code
    assert_equal(code, QueueError.interrupted)
    var next = queue.offer_value(17, controls)
    var next_ready = next.poll(next_context)
    var sent = next_ready.take()
    _ = sent^.take()
    var take_ready = take.poll(take_context)
    var accepted = take_ready.take()
    assert_equal(accepted^.take().into_inner(), 17)
    assert_equal(payloads.usage().active, 0)
    assert_equal(controls.usage().active, 0)


@fieldwise_init
struct CancelFactory(Movable, def() -> Int):
    var token: Cancellation

    def __call__(self) -> Int:
        _ = self.token.request()
        return 23


def cancelled_during_factory() raises:
    var plan = MemoryPlan(256 * 1024)
    var bank = PreparedCancellationBank.prepare_detached(plan, 1, 0)
    var selected = context(bank)
    var token = bank.reserve_detached()
    selected._cancellation = token.try_clone()
    var states = PreparedMemory(1, 4096)
    var payloads = PreparedMemory(2, 4096)
    var controls = PreparedMemory(8, 4096)
    var queue = PreparedQueue[Int](states, payloads, BoundedQueueCapacity(1))
    var factory = CancelFactory(token.try_clone())
    var offer = admitted(queue, selected, factory^, controls)
    var ready = offer.poll(selected)
    var result = ready.take()
    var code = 0
    try:
        _ = result^.take()
    except error:
        code = error.code
    assert_equal(code, QueueError.interrupted)
    assert_true(not queue.try_take_now())
    assert_equal(payloads.usage().active, 0)
    assert_equal(controls.usage().active, 0)


def contextual_take_before_poll() raises:
    var plan = MemoryPlan(256 * 1024)
    var bank = PreparedCancellationBank.prepare_detached(plan, 1, 0)
    var selected = context(bank)
    var states = PreparedMemory(1, 4096)
    var payloads = PreparedMemory(2, 4096)
    var controls = PreparedMemory(8, 4096)
    var queue = PreparedQueue[Int](states, payloads, QueueCapacity.rendezvous)
    var take = queue.take_with_context(selected, controls)
    selected.request_cancel()
    var fresh = RunContext()
    var ready = take.poll(fresh)
    assert_true(Bool(ready))
    var result = ready.take()
    var code = 0
    try:
        _ = result^.take()
    except error:
        code = error.code
    assert_equal(code, QueueError.interrupted)
    assert_equal(controls.usage().active, 0)
    assert_equal(payloads.usage().active, 0)


def contextual_take_refusal() raises:
    var plan = MemoryPlan(256 * 1024)
    var bank = PreparedCancellationBank.prepare_detached(plan, 1, 0)
    var held = bank.reserve_detached()
    var selected = context(bank)
    var queue = PreparedQueue[Int].prepare(
        plan, QueueCapacity.rendezvous, PreparedQueueCapacity(1, 1, 1)
    )
    var code = 0
    try:
        var unexpected = queue.take_with_context(selected)
        _ = unexpected^
    except error:
        assert_equal(error.code, QueueError.memory_refused)
        if case .some(reason) = error.memory:
            code = reason.code
    assert_equal(code, MemoryError.NoSlot)
    assert_true(not selected.interrupted())
    assert_equal(queue.size_now(), 0)
    # The same borrowed context and retained taker capability remain reusable
    # after releasing the actual exhausted token generation.
    _ = held^
    var take = queue.take_with_context(selected)
    selected.request_cancel()
    var fresh = RunContext()
    var ready = take.poll(fresh)
    var result = ready.take()
    code = 0
    try:
        _ = result^.take()
    except error:
        code = error.code
    assert_equal(code, QueueError.interrupted)


def main() raises:
    cancelled_taker()
    cancelled_offer()
    cancelled_during_factory()
    contextual_take_before_poll()
    contextual_take_refusal()
