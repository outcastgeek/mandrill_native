"""Partition owner retention, bounded reuse, close and reentrant key retirement."""
from std.testing import assert_equal, assert_true
from effect.concurrent.partitioned_semaphore import (
    PreparedPartitionedSemaphore,
    PartitionRefusal,
)
from effect.concurrent.semaphore import (
    Semaphore,
    SemaphoreMemory,
    SemaphoreError,
    PositiveWeight,
)
from effect.memory import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    SharedSlot,
    MemoryError,
)
from effect.runtime.poll import RunContext
from effect.runtime.wake import _RunWake
from effect.core.outcome import Outcome
from effect.core.capture import UnsafeAuditedCapture


struct Instances:
    pass


def int_less(left: Int, right: Int) -> Bool:
    return left < right


def inventory(partitions: Int) raises -> SemaphoreMemory:
    var backing = PreparedMemory(partitions, 8192)
    var recipes = PreparedMemory(16, 2048)
    var plan = MemoryPlan(32768)
    var states = plan.partition(Partition[Instances](partitions, 256))
    var result = SemaphoreMemory.prepare(
        states^, backing, PositiveWeight(1), 2, recipes
    )
    _ = plan^.seal()
    return result^


def take_partition[
    K: Movable & Deinitable
](var result: Outcome[Semaphore, PartitionRefusal[K]]) raises -> Semaphore:
    try:
        return result^.take()
    except failure:
        raise Error("unexpected partition admission refusal")


def partition_memory_code(failure: PartitionRefusal[Int]) -> Int:
    if case .some(error) = failure.error.memory:
        return error.code
    return -1


def owner_retention_and_reuse() raises:
    var states = PreparedMemory(1, 4096)
    var entries = PreparedMemory(2, 4096)
    var index = PreparedPartitionedSemaphore[Int, int_less].prepare(
        states, entries, inventory(1), PositiveWeight(1), 1
    )
    var handle = take_partition(index.partition(10))
    assert_equal(index.prune_idle_now(), 0)
    var another = handle.try_clone()
    _ = handle^
    assert_equal(index.prune_idle_now(), 0)
    _ = another^
    assert_equal(index.prune_idle_now(), 1)
    assert_equal(index.partition_count(), 0)

    var selected = take_partition(index.partition(20))
    var issued_ready = selected.try_acquire_now(PositiveWeight(1))
    var issued = issued_ready.take()
    var waiting = selected._engine.acquire(PositiveWeight(1))
    var context = RunContext()
    assert_true(not waiting.poll(context))
    _ = selected^
    assert_equal(index.prune_idle_now(), 0)
    assert_true(issued.release_now())
    assert_equal(index.prune_idle_now(), 0)
    var ready = waiting.poll(context)
    assert_true(Bool(ready))
    var granted = ready.take().take()
    _ = waiting^
    assert_equal(index.prune_idle_now(), 0)
    assert_true(granted.release_now())
    assert_equal(index.prune_idle_now(), 1)
    assert_equal(index.partition_count(), 0)

    # The sole physical semaphore slot can now serve an unrelated partition.
    var reused = take_partition(index.partition(30))
    assert_equal(reused.available_now(), 1)
    var refused = index.partition(40)
    assert_true(refused.is_failure())
    var code = refused.visit(
        lambda (value: Semaphore) -> Int: -1,
        lambda (failure: PartitionRefusal[Int]) -> Int: failure.error.code,
    )
    assert_equal(code, SemaphoreError.memory_refused)
    assert_equal(
        refused.visit(
            lambda (value: Semaphore) -> Int: -1, partition_memory_code
        ),
        MemoryError.NoSlot,
    )
    assert_equal(index.partition_count(), 1)
    assert_equal(reused.available_now(), 1)
    _ = reused^
    assert_equal(index.prune_idle_now(), 1)
    var fresh = take_partition(index.partition(40))
    assert_equal(fresh.available_now(), 1)
    _ = fresh^
    assert_equal(index.prune_idle_now(), 1)


def close_pending_and_issued() raises:
    var states = PreparedMemory(1, 4096)
    var entries = PreparedMemory(2, 4096)
    var index = PreparedPartitionedSemaphore[Int, int_less].prepare(
        states, entries, inventory(1), PositiveWeight(1), 1
    )
    var selected = take_partition(index.partition(1))
    var ready = selected.try_acquire_now(PositiveWeight(1))
    var issued = ready.take()
    var waiting = selected._engine.acquire(PositiveWeight(1))
    var wake_memory = PreparedMemory(1, 1024)
    var wake = _RunWake.prepare(wake_memory)
    var context = RunContext()
    context._wake = wake.try_clone()
    assert_true(not waiting.poll(context))
    assert_true(not wake._take_ready())
    assert_true(index.close_now())
    assert_true(wake._take_ready())
    assert_true(not index.close_now())
    assert_equal(index.partition_count(), 0)
    var closed = waiting.poll(context)
    assert_true(Bool(closed))
    var code = 0
    try:
        _ = closed.take().take()
    except error:
        code = error.code
    assert_equal(code, SemaphoreError.closed)
    assert_true(not waiting.poll(context))
    assert_true(issued.release_now())
    assert_true(not issued.release_now())
    assert_equal(selected.available_now(), 1)
    var refused = index.partition(2)
    assert_true(refused.is_failure())
    assert_equal(
        refused.visit(
            lambda (value: Semaphore) -> Int: -1,
            lambda (failure: PartitionRefusal[Int]) -> Int: failure.error.code,
        ),
        SemaphoreError.closed,
    )
    assert_equal(index.prune_idle_now(), 0)


def key_less(left: ReentrantKey, right: ReentrantKey) -> Bool:
    return left.number < right.number


@fieldwise_init
struct Probe(Movable, UnsafeAuditedCapture):
    var owner: Optional[PreparedPartitionedSemaphore[ReentrantKey, key_less]]
    var drops: Int
    var seen_count: Int
    var busy_code: Int

    @staticmethod
    def audit_capture():
        # Only owning SharedSlot/index handles; the fixture breaks its temporary
        # probe/index ownership cycle explicitly after retiring every keyed row.
        pass


@fieldwise_init
struct ReentrantKey(Movable, UnsafeAuditedCapture):
    var number: Int
    var probe: Optional[SharedSlot[Probe]]

    @staticmethod
    def audit_capture():
        # The recursive probe edge owns its SharedSlot and borrows no stack data.
        pass

    def __deinit__(deinit self):
        if case .some(ref retained) = self.probe:
            var probe = retained._unsafe_mut_pointer()
            probe[].drops += 1
            if case .some(ref owner) = probe[].owner:
                probe[].seen_count = owner.partition_count()
                try:
                    _ = owner.prune_idle_now()
                except error:
                    probe[].busy_code = error.code


def reentrant_key_retirement() raises:
    var records = PreparedMemory(2, 4096)
    var states = PreparedMemory(1, 4096)
    var entries = PreparedMemory(2, 4096)
    var index = PreparedPartitionedSemaphore[ReentrantKey, key_less].prepare(
        states, entries, inventory(2), PositiveWeight(1), 2
    )
    var probe = (
        records.reserve[Probe]()
        .initialize(Probe(index.try_clone(), 0, -1, 0))
        .share()
    )
    var idle = take_partition(
        index.partition(ReentrantKey(1, probe.try_clone()))
    )
    var kept = take_partition(index.partition(ReentrantKey(2, None)))
    _ = idle^
    assert_equal(index.prune_idle_now(), 1)
    assert_equal(probe.value().drops, 1)
    assert_equal(probe.value().seen_count, 1)
    assert_equal(probe.value().busy_code, MemoryError.Busy)
    assert_equal(index.partition_count(), 1)
    assert_equal(kept.available_now(), 1)
    # Closing another moved key also permits querying its closed, empty index.
    var closing = take_partition(
        index.partition(ReentrantKey(3, probe.try_clone()))
    )
    assert_true(index.close_now())
    assert_equal(probe.value().drops, 2)
    assert_equal(probe.value().seen_count, 0)
    assert_equal(closing.available_now(), 1)
    probe._unsafe_mut_pointer()[].owner = None
    _ = closing^
    _ = kept^
    _ = index^
    _ = probe^
    assert_equal(records.usage().active, 0)


def ordinary_growth_and_retirement() raises:
    var root = PreparedMemory(48, 8192)
    var index = PreparedPartitionedSemaphore[Int, int_less].new(
        root, PositiveWeight(1)
    )
    var first = take_partition(index.partition(1))
    var second = take_partition(index.partition(2))
    var third = take_partition(index.partition(3))
    assert_equal(index.partition_count(), 3)
    assert_equal(index.prune_idle_now(), 0)
    var ready = first.try_acquire_now(PositiveWeight(1))
    var issued = ready.take()
    var waiting = first._engine.acquire(PositiveWeight(1))
    var context = RunContext()
    assert_true(not waiting.poll(context))
    _ = first^
    _ = second^
    _ = third^
    assert_equal(index.prune_idle_now(), 2)
    assert_equal(index.partition_count(), 1)
    assert_true(issued.release_now())
    assert_equal(index.prune_idle_now(), 0)
    var granted_ready = waiting.poll(context)
    assert_true(Bool(granted_ready))
    var granted = granted_ready.take().take()
    _ = waiting^
    assert_equal(index.prune_idle_now(), 0)
    assert_true(granted.release_now())
    assert_equal(index.prune_idle_now(), 1)
    assert_equal(index.partition_count(), 0)

    var reused = take_partition(index.partition(4))
    var another = take_partition(index.partition(5))
    assert_equal(index.partition_count(), 2)
    assert_equal(reused.available_now(), 1)
    assert_equal(another.available_now(), 1)
    var held_ready = reused.try_acquire_now(PositiveWeight(1))
    var held = held_ready.take()
    var pending = reused._engine.acquire(PositiveWeight(1))
    var wake_memory = PreparedMemory(1, 1024)
    var wake = _RunWake.prepare(wake_memory)
    context._wake = wake.try_clone()
    assert_true(not pending.poll(context))
    assert_true(not wake._take_ready())
    assert_true(index.close_now())
    assert_true(wake._take_ready())
    assert_true(not index.close_now())
    assert_equal(index.partition_count(), 0)
    var closed = pending.poll(context)
    assert_true(Bool(closed))
    var code = 0
    try:
        _ = closed.take().take()
    except error:
        code = error.code
    assert_equal(code, SemaphoreError.closed)
    assert_true(held.release_now())
    assert_equal(reused.available_now(), 1)
    _ = pending^
    _ = reused^
    _ = another^
    _ = index^
    assert_equal(root.usage().active, 0)


def main() raises:
    owner_retention_and_reuse()
    close_pending_and_issued()
    reentrant_key_retirement()
    ordinary_growth_and_retirement()
