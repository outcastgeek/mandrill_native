from journal import startup_memory
from std.testing import assert_equal, assert_true, assert_false
from effect.transactional import (
    TransactionDomain,
    PreparedTransactionCapacity,
    PreparedTxValuePool,
    TxPubSub,
    TxPubSubOverflow,
    TxPubSubError,
    Journal,
)
from effect.memory.storage import PreparedMemory, MemoryError, MemoryPlan
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from effect.scope.shared import SharedScope
from effect.runtime.poll import RunContext


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def memory_error(error: MemoryError) -> TxPubSubError:
    return TxPubSubError.missing_cell()


def run[
    A: Movable & Deinitable
](
    program: Effect[A, TxPubSubError, Environment], mut env: Environment
) raises -> A:
    try:
        return program._unsafe_run_exit(env).take()
    except:
        raise Error("expected transactional publication stream success")


def ordinary_stream() raises:
    var memory = PreparedMemory(1024, 32768)
    var env = Environment(memory.try_clone())
    var domain = TransactionDomain.new(2, memory)
    var source: TxPubSub[Int]
    try:
        source = TxPubSub[Int].new(
            domain, 2, TxPubSubOverflow.DropOldest, memory
        )
    except:
        raise Error("ordinary publication registration refused")
    var values = PreparedTxValuePool[Int](memory.try_clone())
    var payload = values.store(71)
    var construction = EffectConstruction[TxPubSubError, Environment](
        memory.try_clone(), memory_error
    )
    var cleanup_plan = MemoryPlan(1 << 20)
    var cleanup = PreparedCleanupConfig[TxPubSubError].new(
        PreparedCleanupPool[TxPubSubError].prepare(cleanup_plan, 4, 4),
        memory.try_clone(),
    )
    var scoped = source.stream[Environment](construction, cleanup)
    var scope = SharedScope[TxPubSubError].prepare(memory, 4)
    var reader = run(scoped.open(scope), env)
    var transaction = Journal(domain)
    var published = source.publish_now(transaction, payload)
    try:
        assert_equal(published^.take().sequence, 1)
    except:
        raise Error("ordinary publication failed")
    assert_true(transaction.commit())
    var item = run(reader.pull(), env)
    var next = item.take_next()
    var sequence, value = next.take()
    assert_equal(sequence, 1)
    assert_equal(value.value(), 71)
    _ = run(scope.close[Environment, memory_error](memory), env)
    var closed = reader.pull()._unsafe_run_exit(env)
    assert_true(not closed.is_success())


def main() raises:
    ordinary_stream()
    var domain_capacity = PreparedTransactionCapacity(4, 4, 4, 4, 4)
    var memory = startup_memory(domain_capacity, 64, 4096)
    var buffers = PreparedMemory(16, 512)
    var payloads = PreparedMemory(3, 128)
    var listeners = PreparedMemory(4, 2048)
    var domain = TransactionDomain.prepare(
        memory, memory, memory, memory, domain_capacity
    )
    var values = PreparedTxValuePool[Int](payloads.try_clone())
    var a = values.store(11)
    var b = values.store(22)
    var c = values.store(33)
    var rejecting = TxPubSub[Int].prepare(
        domain, buffers, 1, TxPubSubOverflow(TxPubSubOverflow.Reject)
    )
    var retained = TxPubSub[Int].prepare(
        domain, buffers, 2, TxPubSubOverflow(TxPubSubOverflow.DropOldest)
    )
    var subscription = retained.subscription_after(0, listeners)
    var alias = subscription.try_clone()
    var independent = retained.subscription_after(0, listeners)
    var waiting = subscription.next_operation(memory)
    var context = RunContext()
    assert_false(Bool(waiting.poll(context)))
    var publish = retained.publish(a, memory)
    var abandoned = Journal(domain)
    var ignored = publish.evaluate(abandoned)
    try:
        assert_equal(ignored^.take().sequence, 1)
    except:
        raise Error("unexpected publication refusal")
    _ = abandoned^
    assert_false(Bool(subscription.try_next_now()))
    assert_false(Bool(independent.try_next_now()))
    var first = Journal(domain)
    var one = rejecting.publish_now(first, a)
    try:
        _ = one^.take()
    except error:
        _ = error
        raise Error("unexpected initial publication refusal")
    assert_true(first.commit())
    _ = first^
    var full = Journal(domain)
    var rejected = rejecting.publish_now(full, b)
    var rejected_full = False
    try:
        _ = rejected^.take()
    except error:
        rejected_full = error.code() == TxPubSubError.Full
    assert_true(rejected_full)
    assert_false(full.commit())
    _ = full^
    var updating = Journal(domain)
    var initial = publish.evaluate(updating)
    try:
        _ = initial^.take()
        var second = retained.publish_now(updating, b)
        assert_false(second^.take().dropped_oldest)
        var third = retained.publish_now(updating, c)
        var receipt = third^.take()
        assert_equal(receipt.sequence, 3)
        assert_true(receipt.dropped_oldest)
    except:
        raise Error("unexpected retained publication refusal")
    assert_true(updating.commit())
    _ = updating^
    var lagged = waiting.poll(context)
    var first_available: UInt64 = 0
    try:
        _ = lagged.take().take()
    except reason:
        try:
            var error = reason^.take_expected()
            if error.code() == TxPubSubError.Lagged:
                first_available = error.first_available().value()
        except internal:
            _ = internal^
            raise Error("unexpected internal publication reason")
    assert_equal(first_available, 2)
    _ = waiting^
    var second = alias.try_next_now()
    try:
        var sequence, value = second.take().take()
        assert_equal(sequence, 2)
        assert_equal(value.value(), 22)
    except:
        raise Error("expected retained second publication")
    var third = subscription.try_next_now()
    try:
        var sequence, value = third.take().take()
        assert_equal(sequence, 3)
        assert_equal(value.value(), 33)
    except:
        raise Error("expected retained third publication")
    assert_false(Bool(alias.try_next_now()))
    var independent_lag = independent.try_next_now()
    var lag_position: UInt64 = 0
    try:
        _ = independent_lag.take().take()
    except error:
        lag_position = error.first_available().value()
    assert_equal(lag_position, 2)
    for expected in range(2, 4):
        var item = independent.try_next_now()
        try:
            var sequence, value = item.take().take()
            assert_equal(sequence, UInt64(expected))
            assert_equal(value.value(), 22 if expected == 2 else 33)
        except:
            raise Error("independent subscriber missed a committed publication")
    assert_false(Bool(independent.try_next_now()))
    var cancelled = independent.next_operation(memory)
    cancelled.request_interrupt()
    var cancelled_result = cancelled.poll(context)
    var was_cancelled = False
    try:
        _ = cancelled_result.take().take()
    except reason:
        try:
            was_cancelled = (
                reason^.take_expected().code() == TxPubSubError.Cancelled
            )
        except:
            raise Error("publication cancellation lost its typed error")
    assert_true(was_cancelled)
    _ = cancelled^
    var closing = alias.next_operation(memory)
    assert_false(Bool(closing.poll(context)))
    assert_true(subscription.dispose())
    assert_false(alias.dispose())
    var closed = closing.poll(context)
    var was_disposed = False
    try:
        _ = closed.take().take()
    except reason:
        try:
            was_disposed = reason^.take_expected().is_disposed()
        except:
            raise Error("publication disposal lost its typed error")
    assert_true(was_disposed)
    _ = closing^
    assert_true(independent.dispose())
    _ = independent^
    _ = alias^
    _ = subscription^
    _ = publish^
    _ = rejecting^
    _ = retained^
    _ = a^
    _ = b^
    _ = c^
    _ = values^
    _ = domain^
    assert_equal(memory.usage().active, 0)
    assert_equal(buffers.usage().active, 0)
    assert_equal(payloads.usage().active, 0)
    assert_equal(listeners.usage().active, 0)
    print(
        "transactional pubsub: rollback invisible, typed full, retained"
        " sequences, ordered lag recovery and shared cursor passed"
    )
