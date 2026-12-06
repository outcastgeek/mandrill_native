"""Finite payload reservation, immutable fanout, and final-owner cell reuse."""
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from effect.memory.storage import (
    MemoryPlan,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    Partition,
)
from effect.memory.payload.pool import PreparedPayloadPool
from effect.memory.payload.handles import (
    PreparedPayloadReservation,
    PreparedPayloadLink,
    PreparedPayloadView,
)


struct _LimitedPayloadRegion:
    pass


@fieldwise_init
struct Probe(Movable):
    var candidates: Atomic[Int64]
    var drops: Atomic[Int64]


@fieldwise_init
struct Payload(Movable):
    var number: Int
    var probe: SharedSlot[Probe]

    def __deinit__(deinit self):
        _ = self.probe._unsafe_mut_pointer()[].drops.fetch_add(1)


def candidate(
    probe: SharedSlot[Probe], number: Int
) raises MemoryError -> Payload:
    var retained = probe.try_clone()
    _ = probe._unsafe_mut_pointer()[].candidates.fetch_add(1)
    return Payload(number, retained^)


def publish(
    var reservation: PreparedPayloadReservation[Payload], var value: Payload
) raises -> PreparedPayloadView[Payload]:
    var result = reservation^.publish(value^)
    try:
        return result^.take()
    except rejected:
        raise Error(
            "fresh payload reservation unexpectedly refused publication"
        )


def unpublished(
    var link: PreparedPayloadLink[Payload],
) raises -> PreparedPayloadLink[Payload]:
    var result = link^.into_view()
    try:
        _ = result^.take()
    except original:
        return original^
    raise Error("an unpublished payload link exposed a view")


def reserve_then_build(
    pool: PreparedPayloadPool[Payload], probe: SharedSlot[Probe], number: Int
) raises MemoryError -> Bool:
    # Physical refusal must happen before candidate has application effects.
    var reservation = pool.reserve()
    var value = candidate(probe, number)
    _ = value^
    _ = reservation^
    return True


def main() raises:
    var probes = PreparedMemory(1, 256)
    var probe = (
        probes.reserve[Probe]()
        .initialize(Probe(Atomic[Int64](0), Atomic[Int64](0)))
        .share()
    )
    var plan = MemoryPlan(65536)
    var pool = PreparedPayloadPool[Payload].prepare(plan, 1)
    var alias = pool.try_clone()
    _ = plan^.seal()
    assert_equal(pool.usage().active, 0)

    var reservation = pool.reserve()
    var link = reservation.try_link()
    var linked = link.try_clone()
    link = unpublished(link^)
    assert_equal(probe.value().candidates.load(), 0)
    var refused = False
    try:
        _ = reserve_then_build(alias, probe, 99)
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    assert_equal(probe.value().candidates.load(), 0)

    var view = publish(reservation^, candidate(probe, 7))
    var observed = link^.into_view()
    var linked_view: PreparedPayloadView[Payload]
    try:
        linked_view = observed^.take()
    except unpublished:
        raise Error("published payload link did not become readable")
    var cloned = view.try_clone()
    assert_equal(view.value().number, 7)
    assert_true(view.same_payload(cloned))
    assert_true(view.same_payload(linked_view))
    assert_equal(pool.usage().active, 1)
    _ = view^
    _ = cloned^
    _ = linked_view^
    assert_equal(probe.value().drops.load(), 0)
    _ = linked^
    assert_equal(probe.value().drops.load(), 1)
    assert_equal(pool.usage().active, 0)

    # A new generation starts unpublished even after the preceding published T.
    var reused = pool.reserve()
    var fresh = reused.try_link()
    fresh = unpublished(fresh^)
    _ = fresh^
    var replacement = publish(reused^, candidate(probe, 8))
    assert_equal(replacement.value().number, 8)
    _ = replacement^
    assert_equal(probe.value().candidates.load(), 2)
    assert_equal(probe.value().drops.load(), 2)
    assert_equal(pool.usage().active, 0)

    var zero_plan = MemoryPlan(16384)
    var zero = PreparedPayloadPool[Payload].prepare(zero_plan, 0)
    _ = zero_plan^.seal()
    var unavailable = False
    try:
        _ = zero.reserve()
    except error:
        unavailable = error.code == MemoryError.NoSlot
    assert_true(unavailable)
    assert_equal(zero.usage().active, 0)

    # Pool + writer + one preclaimed link exhaust the selected owner limit.
    # Publication transfers the writer's existing owner without another retain.
    var limited_plan = MemoryPlan(65536)
    var limited_region = limited_plan.partition(
        Partition[_LimitedPayloadRegion](
            1, PreparedPayloadPool[Payload].layout().size(), owner_limit=3
        )
    )
    var limited = PreparedPayloadPool[Payload].prepare(limited_region^)
    _ = limited_plan^.seal()
    var writer = limited.reserve()
    var last_link = writer.try_link()
    var owner_refused = False
    try:
        _ = last_link.try_clone()
    except error:
        owner_refused = error.code == MemoryError.OwnerLimit
    assert_true(owner_refused)
    var at_limit = publish(writer^, candidate(probe, 9))
    var linked_at_limit = last_link^.into_view()
    var final_view: PreparedPayloadView[Payload]
    try:
        final_view = linked_at_limit^.take()
    except unpublished_link:
        raise Error("preclaimed owner failed after publication at owner limit")
    assert_true(at_limit.same_payload(final_view))
    assert_equal(final_view.value().number, 9)
    _ = at_limit^
    assert_equal(probe.value().drops.load(), 2)
    _ = final_view^
    assert_equal(probe.value().candidates.load(), 3)
    assert_equal(probe.value().drops.load(), 3)
    assert_equal(limited.usage().active, 0)
