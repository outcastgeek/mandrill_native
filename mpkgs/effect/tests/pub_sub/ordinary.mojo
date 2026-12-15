"""Ordinary construction and affine/reusable publication consumers."""
from std.testing import assert_equal, assert_true
from effect.concurrent.pub_sub_ordinary import PubSub
from effect.concurrent.pub_sub import (
    PubSubOptions,
    PubSubOverflow,
    ReplayPolicy,
    PubSubError,
)
from effect.concurrent.pub_sub_bound.construction import PubSubConstruction
from effect.concurrent.pub_sub_capacity import PubSubMemoryCapacity
from effect.concurrent.queue import BoundedQueueCapacity
from effect.core.computation import EffectConstruction, HasMemory
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    SharedSlot,
)


@fieldwise_init
struct Environment(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct Errors(FailurePolicy):
    comptime E = PubSubError

    def refusal(self, var reason: Refusal) -> PubSubError:
        return PubSubError(101)

    def interruption(self) -> PubSubError:
        return PubSubError(102)

    def provider_failure(self, reason: ProviderFailure) -> PubSubError:
        return PubSubError(103)

    def defect(self, var reason: Defect) -> PubSubError:
        return PubSubError(104)

    def finalization(
        self, var reason: Finalization[PubSubError]
    ) -> PubSubError:
        return PubSubError(105)


def capacity(error: MemoryError) -> PubSubError:
    return PubSubError(PubSubError.memory_refused, error.copy())


@fieldwise_init
struct Owned(Movable):
    var value: Int


@fieldwise_init
struct Produce(Movable, def() -> Owned):
    var calls: SharedSlot[Int]

    def __call__(self) -> Owned:
        # SAFETY: this fixture invokes callbacks serially.
        self.calls._unsafe_mut_pointer()[] += 1
        return Owned(42)


def main() raises:
    var recipes = PreparedMemory(32, 4096)
    var construction = EffectConstruction[PubSubError, Environment].from_pool(
        recipes, capacity
    )
    var env = Environment(PreparedMemory(64, 4096))
    var empty = Environment(PreparedMemory(0, 4096))
    var options = PubSubOptions(
        BoundedQueueCapacity(2), .backpressure, ReplayPolicy.none()
    )
    var making = PubSub[Owned].make[Environment](construction, options)
    assert_equal(env.memory().usage().active, 0)
    var hub = making.run(env, Errors()).take()
    var alias = hub.try_clone()
    var publication = alias.publish[Environment](construction, Owned(7))
    var code = 0
    try:
        _ = publication.run(empty, Errors()).take()
    except error:
        code = error.code
    assert_equal(code, PubSubError.memory_refused)
    var report = publication.run(env, Errors()).take()
    assert_equal(report.delivered, 0)
    assert_equal(report.dropped, 0)
    try:
        _ = publication.run(env, Errors()).take()
    except error:
        code = error.code
    assert_equal(code, PubSubError.value_consumed)
    var counters = PreparedMemory(1, 512)
    var calls = counters.reserve[Int]().initialize(0).share()
    var fresh = hub.publish_with[Environment, Produce](
        construction, Produce(calls.try_clone())
    )
    assert_equal(calls.value(), 0)
    for _ in range(2):
        assert_equal(fresh.run(env, Errors()).take().delivered, 0)
    assert_equal(calls.value(), 2)
    assert_true(hub._hub.shutdown_now(.discard))
    try:
        _ = fresh.run(env, Errors()).take()
    except error:
        code = error.code
    assert_equal(code, PubSubError.shutdown)
    assert_equal(calls.value(), 3)
    var direct = PubSub[Owned].new(options, env.memory())
    assert_equal(direct._hub.subscriber_count(), 0)
    var plan = MemoryPlan(1024 * 1024)
    var payloads = PreparedMemory(16, 4096)
    var storage = PubSubConstruction[Owned].prepare(
        plan,
        options,
        PubSubMemoryCapacity(UInt(2), UInt(2), UInt(2)),
        1,
        payloads,
    )
    var invalid = PubSubOptions(
        BoundedQueueCapacity(2), .backpressure, ReplayPolicy.last(3)
    )
    try:
        _ = PubSub[Owned].new(invalid, env.memory())
    except error:
        code = error.code
    assert_equal(code, PubSubError.invalid_replay)
    var bounded = PubSub[Owned].new_with_memory(storage)
    assert_equal(bounded._hub.subscriber_count(), 0)
    var bounded_publication = bounded.publish[Environment](
        construction, Owned(9)
    )
    assert_true(bounded_publication.run(env, Errors()).is_success())
