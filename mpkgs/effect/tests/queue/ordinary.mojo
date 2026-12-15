"""Ordinary queue ownership and reusable callback consumers."""
from std.testing import assert_equal, assert_true, assert_false
from effect.concurrent.queue.ordinary import AsyncQueue
from effect.concurrent.queue import QueueError, QueueCapacity, QueueShutdown
from effect.core.computation import EffectConstruction, HasMemory, _GraphState
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.runtime.poll import RunContext


struct Errors(FailurePolicy):
    comptime E = QueueError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> QueueError:
        return QueueError(
            104,
            MemoryError(
                reason.code, reason.requested_bytes, reason.available_bytes
            ),
        )

    def interruption(self) -> QueueError:
        return QueueError(102, None)

    def provider_failure(self, reason: ProviderFailure) -> QueueError:
        return QueueError(103, None)

    def defect(self, var reason: Defect) -> QueueError:
        return QueueError(105, None)

    def finalization(self, var reason: Finalization[QueueError]) -> QueueError:
        return QueueError(106, None)


@fieldwise_init
struct Environment(HasMemory):
    var storage: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


def capacity(error: MemoryError) -> QueueError:
    return QueueError(QueueError.memory_refused, error.copy())


@fieldwise_init
struct Owned(Movable):
    var value: Int


@fieldwise_init
struct Factory(Movable, def() -> Owned):
    var calls: SharedSlot[Int]

    def __call__(self) -> Owned:
        # SAFETY: this source fixture drives callback invocations serially.
        self.calls._unsafe_mut_pointer()[] += 1
        return Owned(42)


def main() raises:
    var recipes = PreparedMemory(64, 2048)
    var construction = EffectConstruction[QueueError, Environment].from_pool(
        recipes, capacity
    )
    var env = Environment(PreparedMemory(64, 2048))
    var starved = Environment(PreparedMemory(0, 2048))
    var created = AsyncQueue[Owned].make[Environment](construction, .unbounded)
    assert_equal(env.memory().usage().active, 0)
    var queue = created.run(env, Errors()).take()
    var alias = queue.try_clone()
    var candidate = queue.offer[Environment](construction, Owned(7))
    var code = 0
    try:
        _ = candidate.run(starved, Errors()).take()
    except error:
        code = error.code
    assert_equal(code, QueueError.memory_refused)
    assert_true(candidate.run(env, Errors()).is_success())
    var taking = alias.take[Environment](construction)
    assert_equal(taking.run(env, Errors()).take().value, 7)
    try:
        _ = candidate.run(env, Errors()).take()
    except error:
        code = error.code
    assert_equal(code, 105)
    var counters = PreparedMemory(1, 512)
    var calls = counters.reserve[Int]().initialize(0).share()
    var repeated = queue.offer_with[Environment, Factory](
        construction, Factory(calls.try_clone())
    )
    assert_equal(calls.value(), 0)
    for _ in range(2):
        assert_true(repeated.run(env, Errors()).is_success())
        assert_equal(taking.run(env, Errors()).take().value, 42)
    assert_equal(calls.value(), 2)
    var shutdown = queue.shutdown[Environment](construction, .drain)
    assert_true(shutdown.run(env, Errors()).is_success())
    try:
        _ = repeated.run(env, Errors()).take()
    except error:
        code = error.code
    assert_equal(code, QueueError.shutdown)
    assert_equal(calls.value(), 2)
    var sized = queue.size[Environment](construction)
    assert_equal(sized.run(env, Errors()).take(), 0)

    var integers = AsyncQueue[Int].new(env.memory(), .unbounded)
    var cloned = integers.offer_cloned[Environment](construction, 9)
    for _ in range(2):
        assert_true(cloned.run(env, Errors()).is_success())
    var integer_size = integers.size[Environment](construction)
    assert_equal(integer_size.run(env, Errors()).take(), 2)
    var integer_take = integers.take[Environment](construction)
    for _ in range(2):
        assert_equal(integer_take.run(env, Errors()).take(), 9)

    var rendezvous = AsyncQueue[Int].new(env.memory(), .rendezvous)
    var meeting = rendezvous.offer[Environment](construction, 10)
    var cursor = _GraphState[NoneType, QueueError, Environment]()
    var context = RunContext()
    assert_false(Bool(cursor._unsafe_poll(meeting, env, context)))
    var receiving = rendezvous.take[Environment](construction)
    assert_equal(receiving.run(env, Errors()).take(), 10)
    var completed = cursor._unsafe_poll(meeting, env, context)
    assert_true(Bool(completed))
    var offered = completed.take()
    try:
        _ = offered^.take()
    except reason:
        raise Error("rendezvous offer did not complete")
