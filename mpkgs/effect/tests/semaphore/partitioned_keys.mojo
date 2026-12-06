"""Bounded keyed semaphore assertions with move-only application keys."""
from std.testing import assert_equal, assert_false, assert_true
from effect.concurrent.partitioned_semaphore import PreparedPartitionedSemaphore
from effect.concurrent.partitioned_effect import PartitionedSemaphore
from effect.concurrent.semaphore import (
    PositiveWeight,
    Semaphore,
    SemaphoreError,
    SemaphoreMemory,
)
from effect.core.outcome import Outcome
from effect.memory.storage import (
    HasMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
)
from effect.runtime.async_run import start_effect
from partitioned_support import Environment, Errors, Key, less


struct Instances:
    pass


@fieldwise_init
struct FactoryEnvironment(HasMemory):
    var work: PreparedMemory
    var calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work


def fresh_key(
    mut environment: FactoryEnvironment,
) -> Outcome[Key, SemaphoreError]:
    environment.calls += 1
    return Outcome[Key, SemaphoreError].success(Key(7))


def select(
    engine: PreparedPartitionedSemaphore[Key, less], identity: Int
) raises -> Semaphore:
    try:
        return engine.partition(Key(identity)).take()
    except refusal:
        raise Error("unexpected partition admission refusal")


def main() raises:
    ordinary_growth()
    var construction = PreparedMemory(64, 4096)
    var backing = PreparedMemory(2, 16384)
    var plan = MemoryPlan(32768)
    var instances = plan.partition(Partition[Instances](2, 512))
    var two = PositiveWeight(2)
    var one = PositiveWeight(1)
    # Exactly two partitions and two queued records in each partition.
    var inventory = SemaphoreMemory.prepare(
        instances^, backing, two, 2, construction
    )
    _ = plan^.seal()
    var states = PreparedMemory(1, 4096)
    var index = PreparedMemory(2, 4096)
    var engine = PreparedPartitionedSemaphore[Key, less].prepare(
        states, index, inventory^, two, 2
    )
    var selected = select(engine, 7)
    var sibling = select(engine, 9)
    assert_equal(engine.partition_count(), 2)
    var refusal_seen = False
    try:
        _ = engine.partition(Key(42)).take()
    except refusal:
        refusal_seen = True
        assert_equal(refusal.error.code, SemaphoreError.memory_refused)
        if case .some(memory) = refusal.error.memory:
            assert_equal(memory.code, MemoryError.NoSlot)
        else:
            assert_true(False)
        var original = refusal^.take_key()
        assert_equal(original.identity, 42)
    assert_true(refusal_seen)
    assert_equal(engine.partition_count(), 2)

    var partitions = PartitionedSemaphore[Key, less](
        unsafe_engine=engine.try_clone()
    )
    var work = PreparedMemory(96, 4096)
    var environment = Environment(work.try_clone())
    var occupied = selected.try_acquire_now(two)
    var held = occupied.take()
    var first = partitions.acquire[Environment](Key(7), two, construction)
    var second = partitions.acquire[Environment](Key(7), one, construction)
    var head, observed_head = start_effect(
        Errors(), first^, Environment(work.try_clone())
    ).take()
    var tail, observed_tail = start_effect(
        Errors(), second^, Environment(work.try_clone())
    ).take()
    assert_false(head.poll())
    assert_false(tail.poll())
    # A different key progresses while both same-key acquisitions are queued.
    var independent = partitions.acquire[Environment](Key(9), two, construction)
    var other = independent.run(environment, Errors()).take()
    assert_equal(sibling.available_now(), 0)
    assert_true(other.release_now())

    var full = partitions.acquire[Environment](Key(7), one, construction)
    var exhausted = 0
    try:
        _ = full.run(environment, Errors()).take()
    except error:
        exhausted = error.code
        if case .some(memory) = error.memory:
            assert_equal(memory.code, MemoryError.NoSlot)
    assert_equal(exhausted, SemaphoreError.memory_refused)
    assert_equal(selected.available_now(), 0)
    assert_true(held.release_now())
    # Poll the tail first: its smaller request must not pass the FIFO head.
    assert_false(tail.poll())
    assert_true(head.poll())
    var first_ready = observed_head.poll()
    var first_permit = first_ready.take().take()
    assert_equal(selected.available_now(), 0)
    assert_false(tail.poll())
    assert_true(first_permit.release_now())
    assert_true(tail.poll())
    var second_ready = observed_tail.poll()
    var second_permit = second_ready.take().take()
    assert_equal(selected.available_now(), 1)
    assert_true(second_permit.release_now())
    assert_equal(selected.available_now(), 2)

    var acquired = selected.try_acquire_now(two)
    var held_again = acquired.take()
    var cancelling = partitions.acquire[Environment](Key(7), one, construction)
    var cancelled, observed_cancelled = start_effect(
        Errors(), cancelling^, Environment(work.try_clone())
    ).take()
    assert_false(cancelled.poll())
    cancelled.request_cancel()
    assert_true(cancelled.poll())
    var cancelled_ready = observed_cancelled.poll()
    var interruption = 0
    try:
        _ = cancelled_ready.take().take()
    except error:
        interruption = error.code
    assert_equal(interruption, SemaphoreError.interrupted)
    assert_equal(selected.available_now(), 0)
    assert_true(held_again.release_now())
    assert_equal(selected.available_now(), 2)

    var once = partitions.acquire[Environment](Key(7), one, construction)
    var once_permit = once.run(environment, Errors()).take()
    assert_true(once_permit.release_now())
    var consumed = 0
    try:
        _ = once.run(environment, Errors()).take()
    except error:
        consumed = error.code
    assert_equal(consumed, SemaphoreError.partition_key_consumed)
    var factory_environment = FactoryEnvironment(work.try_clone(), 0)
    var invalid = partitions.acquire_with[FactoryEnvironment, fresh_key](
        PositiveWeight(3), construction
    )
    var invalid_code = 0
    try:
        _ = invalid.run(factory_environment, Errors()).take()
    except error:
        invalid_code = error.code
    assert_equal(invalid_code, SemaphoreError.exceeds_capacity)
    assert_equal(factory_environment.calls, 0)
    var reusable = partitions.acquire_with[FactoryEnvironment, fresh_key](
        one, construction
    )
    var fresh_first = reusable.run(factory_environment, Errors()).take()
    assert_true(fresh_first.release_now())
    var fresh_second = reusable.run(factory_environment, Errors()).take()
    assert_true(fresh_second.release_now())
    assert_equal(factory_environment.calls, 2)
    assert_equal(selected.available_now(), 2)


def ordinary_growth() raises:
    # These are normal finite root slots; admission exhausts actual backing.
    var root = PreparedMemory(24, 8192)
    var engine = PreparedPartitionedSemaphore[Key, less].new(
        root, PositiveWeight(2)
    )
    var admitted = 0
    var rejected_identity = -1
    var refused = False
    for identity in range(64):
        var accepted: Optional[Semaphore] = None
        try:
            accepted = engine.partition(Key(identity)).take()
        except refusal:
            assert_equal(refusal.error.code, SemaphoreError.memory_refused)
            if case .some(memory) = refusal.error.memory:
                assert_equal(memory.code, MemoryError.NoSlot)
            else:
                assert_true(False)
            var candidate = refusal^.take_key()
            rejected_identity = candidate.identity
            assert_equal(rejected_identity, identity)
            refused = True
            break
        var partition = accepted.take()
        assert_equal(partition.available_now(), 2)
        admitted += 1
    assert_true(refused)
    assert_true(admitted > 4)
    assert_equal(engine.partition_count(), admitted)
    assert_equal(rejected_identity, admitted)
    var before = root.usage()
    # Lookup every previously inserted key after exhaustion, twice. Matching
    # a move-only candidate neither replaces its partition nor grows storage.
    for repeated in range(2):
        for identity in range(admitted):
            var existing = select(engine, identity)
            assert_equal(existing.available_now(), 2)
            var ready = existing.try_acquire_now(PositiveWeight(1))
            var permit = ready.take()
            assert_equal(existing.available_now(), 1)
            assert_true(permit.release_now())
    var after = root.usage()
    assert_equal(after.active, before.active)
    assert_equal(after.active_payload, before.active_payload)
    assert_equal(after.attempts, before.attempts)
    assert_equal(engine.partition_count(), admitted)
