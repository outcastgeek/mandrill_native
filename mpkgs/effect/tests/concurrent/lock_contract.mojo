"""Owned value inspection preserves the distinct value and metadata contracts."""
from std.testing import assert_equal, assert_true, assert_false
from effect.concurrent.reference import AtomicRef
from effect.concurrent.deferred import Deferred, DeferredError, SharedExit
from effect.concurrent.synchronized_ref import SynchronizedRefMemory
from effect.core.computation import Exit
from effect.core.outcome import (
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import PreparedMemory, SharedSlot, SlotLease


@fieldwise_init
struct Owned(Movable):
    var payload: SlotLease[Int]
    var drops: SharedSlot[Int]

    def __deinit__(deinit self):
        self.drops._unsafe_mut_pointer()[] += 1


def number(value: Owned) -> Int:
    return value.payload.value()


def mutate(mut value: Owned) -> Int:
    value.payload.value() += 3
    return value.payload.value()


def atomic_value() raises:
    var controls = PreparedMemory(4, 2048)
    var payloads = PreparedMemory(2, 64)
    var drops = controls.reserve[Int]().initialize(0).share()
    var admitted = AtomicRef[Owned].prepare(
        controls,
        Owned(payloads.reserve[Int]().initialize(17), drops.try_clone()),
    )
    var reference: AtomicRef[Owned]
    try:
        reference = admitted^.take()
    except:
        raise Error("reference admission refused")
    var alias = reference.try_clone()
    assert_equal(reference.with_now(number), 17)
    assert_equal(alias.modify_in_place_now(mutate), 20)
    assert_equal(reference.with_now(number), 20)
    var previous = reference.replace_now(
        Owned(payloads.reserve[Int]().initialize(31), drops.try_clone())
    )
    assert_equal(number(previous), 20)
    assert_equal(alias.with_now(number), 31)
    assert_equal(drops.value(), 0)
    _ = previous^
    assert_equal(drops.value(), 1)
    _ = reference^
    assert_equal(alias.with_now(number), 31)
    _ = alias^
    assert_equal(drops.value(), 2)
    assert_equal(payloads.usage().active, 0)


def metadata(
    value: Owned,
    deferred: Deferred[Owned, Owned],
    observed: SharedExit[Owned, Owned],
) -> Int:
    try:
        var clone = observed.try_clone()
        _ = clone^
    except:
        return -10
    try:
        var shared = deferred.try_share()
        if not shared:
            return -11
        _ = shared^
    except:
        return -12
    try:
        _ = deferred.try_take_owned()
    except error:
        return number(value) if error.code == DeferredError.Shared else -13
    return -14


def inspect_shared(
    observed: SharedExit[Owned, Owned], deferred: Deferred[Owned, Owned]
) -> Int:
    def success(value: Owned) {observed, deferred} -> Int:
        return metadata(value, deferred, observed)

    def failure(reason: FailureReason[Owned]) {observed, deferred} -> Int:
        def expected(value: Owned) {observed, deferred} -> Int:
            return metadata(value, deferred, observed)

        return reason.visit(
            expected,
            lambda (error: Refusal) -> Int: -20,
            lambda () -> Int: -21,
            lambda (error: ProviderFailure) -> Int: -22,
            lambda (error: Defect) -> Int: -23,
            lambda (error: Finalization[Owned]) -> Int: -24,
        )

    return observed.visit(success, failure)


def shared_original(failed: Bool) raises:
    var controls = PreparedMemory(4, 2048)
    var payloads = PreparedMemory(1, 64)
    var drops = controls.reserve[Int]().initialize(0).share()
    var deferred = Deferred[Owned, Owned].prepare(controls)
    var value = Owned(payloads.reserve[Int]().initialize(41), drops.try_clone())
    var rejected: Optional[Exit[Owned, Owned]]
    if failed:
        rejected = deferred.publish_now(
            Exit[Owned, Owned].failure(FailureReason[Owned].expected(value^))
        )
    else:
        rejected = deferred.publish_now(Exit[Owned, Owned].success(value^))
    assert_false(rejected)
    var shared = deferred.try_share()
    assert_true(Bool(shared))
    var observed = shared.take()
    # Only metadata reenters. Recursively visiting this payload is unsupported.
    assert_equal(inspect_shared(observed, deferred), 41)
    assert_equal(drops.value(), 0)
    assert_equal(payloads.usage().active, 1)
    _ = observed^
    var transferred = deferred.try_take_owned()
    assert_true(Bool(transferred))
    var original = transferred.take()
    assert_equal(original.is_failure(), failed)
    assert_equal(drops.value(), 0)
    _ = original^
    assert_equal(drops.value(), 1)
    assert_equal(payloads.usage().active, 0)


def snapshot_inspection() raises:
    var backing = PreparedMemory(16, 16384)
    var storage = SynchronizedRefMemory[Owned].prepare(backing, 1, 1, 1)
    var payloads = PreparedMemory(1, 64)
    var drops = backing.reserve[Int]().initialize(0).share()
    var reference = storage.reserve().initialize(
        Owned(payloads.reserve[Int]().initialize(73), drops.try_clone())
    )
    var snapshot = reference.read_now()

    def inspect(value: Owned) {reference} -> Int:
        try:
            var reentered = reference.read_now()
            return number(value) + reentered.with_now(number)
        except:
            return -1

    assert_equal(snapshot.with_now(inspect), 146)
    _ = reference^
    assert_equal(snapshot.with_now(number), 73)
    assert_equal(drops.value(), 0)
    _ = snapshot^
    assert_equal(drops.value(), 1)
    assert_equal(payloads.usage().active, 0)


def main() raises:
    comptime assert not conforms_to(
        Owned, Copyable
    ), "inspection must not require payload copies"
    atomic_value()
    shared_original(False)
    shared_original(True)
    snapshot_inspection()
