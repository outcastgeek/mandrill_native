"""Committed initial snapshot plus native coalesced transactional change source."""
from std.testing import assert_equal, assert_true
from effect.reactivity.source import ReactiveStateSource
from effect.reactivity.tx_source import TxSubscriptionSource
from effect.transactional import (
    TransactionDomain,
    PreparedTransactionCapacity,
    PreparedTxValuePool,
    TxSubscriptionRef,
    TxSubscriptionError,
    Journal,
)
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.scope.shared import SharedScope


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def capacity(error: MemoryError) -> TxSubscriptionError:
    return TxSubscriptionError(TxSubscriptionError.MissingCell)


def run[
    A: Movable & Deinitable
](
    program: Effect[A, TxSubscriptionError, Environment],
    mut environment: Environment,
) raises -> A:
    try:
        return program._unsafe_run_exit(environment).take()
    except reason:
        raise Error("expected transactional state source success")


def main() raises:
    var memory = PreparedMemory(1024, 32768)
    var domain = TransactionDomain.prepare(
        memory,
        memory,
        memory,
        memory,
        PreparedTransactionCapacity(4, 4, 4, 4, 4),
    )
    var reference = TxSubscriptionRef[Int].prepare(domain, 1)
    var construction = EffectConstruction[TxSubscriptionError, Environment](
        memory.try_clone(), capacity
    )
    var source = TxSubscriptionSource[Int, Environment].new(
        reference.try_clone(), construction.try_clone()
    )
    comptime assert conforms_to(type_of(source), ReactiveStateSource)
    var environment = Environment(memory.try_clone())
    var current = run(source.read(), environment)
    assert_equal(current.value(), 1)
    var committed = run(
        reference.read_committed[Environment](construction), environment
    )
    assert_equal(committed.value(), 1)
    var snapshot, subscription = run(
        reference.subscribe[Environment](construction), environment
    )
    assert_equal(snapshot.value(), 1)
    var plan = MemoryPlan(1 << 20)
    var cleanup = PreparedCleanupConfig[TxSubscriptionError].new(
        PreparedCleanupPool[TxSubscriptionError].prepare(plan, 4, 4),
        memory.try_clone(),
    )
    var scope = SharedScope[TxSubscriptionError].prepare(memory, 4)
    var changes = reference.stream[Environment](construction, cleanup)
    var reader = run(changes.open(scope), environment)
    var values = PreparedTxValuePool[Int](memory.try_clone())
    var replacement = values.store(2)
    var update = reference.set[TxSubscriptionError](replacement, memory)
    var journal = Journal(domain)
    _ = update.evaluate(journal)^.take()
    assert_true(journal.commit())
    var next = run(subscription.next[Environment](construction), environment)
    assert_equal(next.value(), 2)
    assert_true(subscription.dispose())
    var initial = run(reader.pull(), environment)
    var first = initial.take_next()
    assert_equal(first.take().value(), 1)
    var changed = run(reader.pull(), environment)
    var second = changed.take_next()
    assert_equal(second.take().value(), 2)
    _ = run(scope.close[Environment, capacity](memory), environment)
    assert_true(not reader.pull()._unsafe_run_exit(environment).is_success())
