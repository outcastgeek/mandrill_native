"""Atomic snapshot/current ownership and cold publication descriptions."""
from std.testing import assert_equal
from effect.concurrent.subscription_ref import SubscriptionRef
from effect.concurrent.pub_sub import (
    PubSubError,
    PubSubOverflow,
    PubSubShutdown,
)
from effect.memory.storage import HasMemory, PreparedMemory, MemoryError
from effect.core.computation import EffectConstruction


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def classify(error: MemoryError) -> PubSubError:
    return PubSubError(PubSubError.memory_refused, error.copy())


def allow(unused: NoneType, value: Int) -> Bool:
    return True


def main() raises:
    var controls = PreparedMemory(64, 4096)
    var reference = SubscriptionRef[Int].new(
        42, 4, PubSubOverflow.drop_oldest, controls
    )
    assert_equal(reference.read_now().value(), 42)
    var snapshot = reference.subscribe_now()
    assert_equal(snapshot.value.value(), 42)
    var clone = reference.try_clone()
    var construction = EffectConstruction[PubSubError, Environment].from_pool(
        controls, classify
    )
    var read = clone.read[Environment](construction)
    var subscription = clone.subscribe[Environment](construction)
    var set = clone.set[Environment](43, construction)
    var guarded = clone.set_with_guard[NoneType, allow, Environment](
        44, None, construction
    )
    var shutdown = clone.shutdown[Environment](
        PubSubShutdown.drain, construction
    )
    var unit = SubscriptionRef[NoneType].new(
        None, 1, PubSubOverflow.drop_oldest, controls
    )
    var unit_set = unit.set[Environment](None, construction)
    # Constructing either cold publication does not mutate the observed value.
    assert_equal(reference.read_now().value(), 42)
    _ = read^
    _ = subscription^
    _ = set^
    _ = guarded^
    _ = shutdown^
    _ = unit_set^
