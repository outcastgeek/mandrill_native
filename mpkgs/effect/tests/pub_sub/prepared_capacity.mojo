"""Prepared demand measures the regions retained by cloned hub owners."""
from effect.concurrent.pub_sub import (
    PreparedPubSub,
    PreparedPubSubCapacity,
    PreparedPubSubDemand,
    PubSubOptions,
    PubSubOverflow,
    ReplayPolicy,
    PubSubError,
    PubSubShutdown,
    PreparedPubSubError,
)
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import MemoryPlan, MemoryError, Partition, RegionKey
from std.testing import assert_equal, assert_true


struct SpareRegion:
    pass


def checked_demand(
    options: PubSubOptions, capacity: PreparedPubSubCapacity
) raises -> PreparedPubSubDemand:
    try:
        return PreparedPubSub[Int].demand(options, capacity, True)
    except error:
        raise Error("unexpected prepared demand refusal", error.kind())


def checked_prepare(
    plan: MemoryPlan, options: PubSubOptions, capacity: PreparedPubSubCapacity
) raises -> PreparedPubSub[Int]:
    try:
        return PreparedPubSub[Int].prepare(plan, options, capacity, True)
    except error:
        raise Error("unexpected prepared hub refusal", error.kind())


def main() raises:
    var options = PubSubOptions(
        BoundedQueueCapacity(2),
        PubSubOverflow.backpressure,
        ReplayPolicy.last(1),
    )
    var capacity = PreparedPubSubCapacity(3, 1, 2, 1)
    var demand = checked_demand(options, capacity)
    assert_equal(demand.links_per_publication, 4)
    assert_equal(demand.shutdown_notifications, 2)
    assert_equal(demand.shutdown_retired_views, 6)
    assert_equal(demand.startup_system_arc_controls, 0)
    assert_equal(demand.startup_system_arc_payload_bytes, 0)
    var plan = MemoryPlan(262144)
    var before = plan.assigned()
    var hub = checked_prepare(plan, options, capacity)
    assert_equal(plan.assigned() - before, demand.region_bytes)
    var spare = plan.partition(Partition[SpareRegion](8, 4096))
    var sealed = plan^.seal()
    var retained = hub.try_clone()
    _ = hub^
    var first = retained.subscribe()
    var second = retained.subscribe()
    var refused = False
    try:
        var unused = retained.subscribe()
    except error:
        refused = True
        assert_equal(error.code, PubSubError.memory_refused)
        assert_equal(error.memory.value().code, MemoryError.NoSlot)
    assert_true(refused)
    assert_equal(retained.subscriber_count(), 2)
    assert_true(first.close_now())
    _ = first^
    var retry = retained.subscribe()
    assert_equal(retained.subscriber_count(), 2)
    assert_equal(spare.select(RegionKey[SpareRegion]()).usage().active, 0)
    assert_true(second.close_now())
    assert_true(retry.close_now())
    _ = second^
    _ = retry^
    assert_true(retained.shutdown_now(PubSubShutdown.discard))
    _ = retained^
    _ = spare^
    _ = sealed^

    # Policy refusal remains distinct from physical/arithmetic refusal.
    var invalid = PubSubOptions(
        BoundedQueueCapacity(1),
        PubSubOverflow.backpressure,
        ReplayPolicy.last(2),
    )
    var invalid_policy = False
    try:
        var unused = PreparedPubSub[Int].demand(invalid, capacity)
    except error:
        invalid_policy = True
        assert_equal(error.kind(), PreparedPubSubError.Policy)
        assert_equal(error.policy_error().code, PubSubError.invalid_replay)
    assert_true(invalid_policy)
    var invalid_physical = False
    try:
        var unused = PreparedPubSub[Int].demand(
            options, PreparedPubSubCapacity(UInt(Int.max) + 1, 1, 2, 1)
        )
    except error:
        invalid_physical = True
        assert_equal(error.kind(), PreparedPubSubError.Memory)
        assert_equal(error.memory_error().code, MemoryError.ArithmeticOverflow)
    assert_true(invalid_physical)
