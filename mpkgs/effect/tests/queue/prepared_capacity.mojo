"""Prepared queue limits charge independent selected physical regions."""
from effect.concurrent.queue._core import (
    PreparedQueue,
    PreparedQueueCapturedOffer,
    QueueCapacity,
    BoundedQueueCapacity,
    QueueError,
)
from effect.concurrent.queue.capacity import PreparedQueueCapacity
from effect.memory.storage import MemoryPlan, MemoryError, Partition, RegionKey
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


struct SpareRegion:
    pass


@fieldwise_init
struct Factory(def() -> Int):
    def __call__(self) -> Int:
        return 42


def accepted_offer(
    queue: PreparedQueue[Int],
) raises -> PreparedQueueCapturedOffer[Int, Factory]:
    try:
        return queue.offer_native(Factory())
    except rejection:
        var error, factory = rejection^.into_parts()
        _ = factory^
        raise Error("unexpected prepared offer admission refusal", error.code)


def offer(queue: PreparedQueue[Int], mut context: RunContext) raises:
    var operation = accepted_offer(queue)
    var ready = operation.poll(context)
    var outcome = ready.take()
    _ = outcome^.take()


def expect_offer_refusal(queue: PreparedQueue[Int]) raises:
    var refused = False
    try:
        var unused = queue.offer_native(Factory())
    except rejection:
        var error, factory = rejection^.into_parts()
        assert_equal(error.code, QueueError.memory_refused)
        assert_equal(error.memory.value().code, MemoryError.NoSlot)
        refused = True
    assert_true(refused)


def main() raises:
    var logical = QueueCapacity.bounded(BoundedQueueCapacity(1))
    var capacity = PreparedQueueCapacity(2, 1, 1)
    var bounded = PreparedQueue[Int].demand(logical, capacity)
    var unbounded = PreparedQueue[Int].demand(.unbounded, capacity)
    var rendezvous = PreparedQueue[Int].demand(.rendezvous, capacity)
    assert_equal(bounded.buffer_slots, 1)
    assert_equal(unbounded.buffer_slots, 2)
    assert_equal(rendezvous.buffer_slots, 0)
    assert_equal(bounded.offer_panic_slots, 7)
    assert_equal(bounded.take_panic_slots, 7)
    assert_equal(bounded.shutdown_panic_slots, 8)
    assert_equal(bounded.shutdown_cleanup_buffers, 2)
    var empty = PreparedQueueCapacity(0, 0, 0)
    assert_equal(PreparedQueue[Int].demand(.rendezvous, empty).buffer_slots, 0)
    var invalid = False
    try:
        var unused = PreparedQueueCapacity(-1, 1, 1)
    except error:
        invalid = True
        assert_equal(error.code, MemoryError.InvalidRange)
    assert_true(invalid)
    var overflow = False
    try:
        var unused = PreparedQueue[Int].demand(
            .unbounded, PreparedQueueCapacity(1, Int.max, 1)
        )
    except error:
        overflow = True
        assert_equal(error.code, MemoryError.ArithmeticOverflow)
    assert_true(overflow)

    var plan = MemoryPlan(131072)
    var before = plan.assigned()
    var queue = PreparedQueue[Int].prepare(plan, logical, capacity)
    assert_equal(plan.assigned() - before, bounded.region_bytes)
    var spare = plan.partition(Partition[SpareRegion](8, 4096))
    var sealed = plan^.seal()
    var context = RunContext()
    offer(queue, context)
    var first_ready = queue.try_take_now()
    var first = first_ready.take()
    offer(queue, context)
    var second_ready = queue.try_take_now()
    var second = second_ready.take()
    assert_equal(queue.size_now(), 0)
    # The two escaped items retain both payload slots despite an empty buffer.
    expect_offer_refusal(queue)
    _ = first^
    offer(queue, context)
    var retry_ready = queue.try_take_now()
    var retry = retry_ready.take()
    assert_equal(retry^.into_inner(), 42)
    _ = second^

    # Two payload slots are free: this refusal is the independent producer cap.
    var held_reservation = queue.reserve_native_offer()
    var producer_refused = False
    try:
        var unused = queue.reserve_native_offer()
    except error:
        producer_refused = True
        assert_equal(error.code, MemoryError.NoSlot)
    assert_true(producer_refused)
    expect_offer_refusal(queue)
    assert_equal(queue.size_now(), 0)
    _ = held_reservation^
    var reservation_retry = queue.reserve_native_offer()
    var started = reservation_retry^.start(Factory())
    assert_equal(queue.size_now(), 0)
    var started_ready = started.poll(context)
    var started_outcome = started_ready.take()
    _ = started_outcome^.take()
    var reserved_item = queue.try_take_now()
    var reserved_value = reserved_item.take()
    assert_equal(reserved_value^.into_inner(), 42)
    var held_taker = queue.take_native()
    var taker_refused = False
    try:
        var unused = queue.take_native()
    except error:
        taker_refused = True
        assert_equal(error.code, MemoryError.NoSlot)
    assert_true(taker_refused)
    _ = held_taker^
    var taker_retry = queue.take_native()
    _ = taker_retry^
    assert_equal(spare.select(RegionKey[SpareRegion]()).usage().active, 0)
    var retained = queue.try_clone()
    _ = queue^
    offer(retained, context)
    var retained_ready = retained.try_take_now()
    var retained_item = retained_ready.take()
    assert_equal(retained_item^.into_inner(), 42)
    _ = retained^
    _ = spare^
    _ = sealed^
