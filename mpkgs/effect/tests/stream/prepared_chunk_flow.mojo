"""Prepared batches preserve admission, ordered remainders and singleton flow."""
from std.atomic import Atomic
from std.testing import assert_equal, assert_false, assert_true
from effect.core.computation import Exit, HasMemory
from effect.core.outcome import FailureReason
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    SharedSlot,
)
from effect.runtime.poll import RunContext
from effect.runtime.wake import _RunWake
from effect.stream.iterable import OwnedStreamIterator
from effect.stream.pull import (
    StreamAdmission,
    PreparedStream,
    CollectOperation,
    _Buffer,
)
from effect.stream.prepared_chunks.storage import (
    PreparedChunkPool,
    PreparedChunkValues,
)
from effect.stream.prepared_chunks.protocol import (
    PreparedChunk,
    PreparedBatchPull,
)
from effect.stream.prepared_chunks.flatten import FlattenPreparedBatches
from effect.stream.prepared_chunks.iterator import PreparedBatchIterator
from effect.stream.prepared_chunks.rechunk import RechunkPreparedBatches


@fieldwise_init
struct Counts(Movable):
    var advances: Atomic[Int64]
    var pulls: Atomic[Int64]
    var closes: Atomic[Int64]
    var ready: Atomic[Int64]


@fieldwise_init
struct Numbers(OwnedStreamIterator):
    comptime Item = Int
    var counts: SharedSlot[Counts]
    var next_number: Int
    var stop: Int

    def next(mut self) -> Optional[Int]:
        _ = self.counts._unsafe_mut_pointer()[].advances.fetch_add(1)
        if self.next_number > self.stop:
            return None
        var number = self.next_number
        self.next_number += 1
        return number


def capacity(error: MemoryError) -> Int:
    return 77


def success[T: Movable & Deinitable](var result: Exit[T, Int]) raises -> T:
    try:
        return result^.take()
    except:
        raise Error("expected prepared batch success")


def present[T: Movable & Deinitable](var value: Optional[T]) raises -> T:
    if not value:
        raise Error("expected a ready prepared batch value")
    return value.take()


def error_code[T: Movable & Deinitable](var result: Exit[T, Int]) raises -> Int:
    try:
        _ = result^.take()
    except reason:
        try:
            return reason^.take_expected()
        except:
            raise Error("expected typed prepared batch refusal")
    raise Error("expected prepared batch refusal")


comptime IteratorBatch = PreparedBatchIterator[Numbers, Int, type_of(capacity)]
comptime Rechunked = RechunkPreparedBatches[IteratorBatch, type_of(capacity)]
comptime Flat = FlattenPreparedBatches[Rechunked]


def iterator_admission(plan: MemoryPlan, counts: SharedSlot[Counts]) raises:
    var pool = PreparedChunkPool[Int].prepare(plan, 1, 2)
    var held = pool.try_checkout()
    var input = IteratorBatch(
        Numbers(counts.try_clone(), 1, 1), pool.try_clone(), capacity
    )
    var context = RunContext()
    var refused = input.poll_chunk(context)
    assert_equal(error_code(refused.take()), 77)
    assert_equal(counts.value().advances.load(), 0)
    _ = held^
    var available = input.poll_chunk(context)
    var chunk = success(available.take())
    var output = present(chunk^.take_values())
    assert_equal(len(output), 1)
    assert_equal(present(output.pop_front()), 1)
    _ = success(present(input.poll_close(context)))
    _ = input^
    assert_equal(len(output), 0)
    _ = output^


def ordered_remainder(plan: MemoryPlan, counts: SharedSlot[Counts]) raises:
    var upstream = PreparedChunkPool[Int].prepare(plan, 1, 4)
    var destination = PreparedChunkPool[Int].prepare(plan, 1, 2)
    var held_destination = destination.try_checkout()
    var input = Rechunked(
        IteratorBatch(
            Numbers(counts.try_clone(), 1, 5), upstream.try_clone(), capacity
        ),
        destination.try_clone(),
        capacity,
    )
    var context = RunContext()
    var before = counts.value().advances.load()
    var initially_refused = input.poll_chunk(context)
    assert_equal(error_code(initially_refused.take()), 77)
    assert_equal(counts.value().advances.load(), before)
    _ = held_destination^
    var first = success(present(input.poll_chunk(context)))
    var values = present(first^.take_values())
    assert_equal(len(values), 2)
    assert_equal(counts.value().advances.load() - before, 4)
    var refused = input.poll_chunk(context)
    assert_equal(error_code(refused.take()), 77)
    assert_equal(counts.value().advances.load() - before, 4)
    assert_equal(present(values.pop_front()), 1)
    assert_equal(present(values.pop_front()), 2)
    _ = values^
    var second = success(present(input.poll_chunk(context)))
    var remainder = present(second^.take_values())
    assert_equal(counts.value().advances.load() - before, 4)
    assert_equal(present(remainder.pop_front()), 3)
    assert_equal(present(remainder.pop_front()), 4)
    _ = remainder^
    var last = success(present(input.poll_chunk(context)))
    var retained = present(last^.take_values())
    assert_equal(counts.value().advances.load() - before, 6)
    assert_equal(len(retained), 1)
    _ = success(present(input.poll_close(context)))
    _ = input^
    _ = upstream^
    _ = destination^
    assert_equal(present(retained.pop_front()), 5)
    _ = retained^


@fieldwise_init
struct Delayed(PreparedBatchPull):
    comptime Item = Int
    comptime Error = Int
    var counts: SharedSlot[Counts]
    var pool: PreparedChunkPool[Int]
    var wake: Optional[_RunWake]
    var emitted: Bool

    def poll_chunk(
        mut self, mut context: RunContext
    ) -> Optional[Exit[PreparedChunk[Int], Int]]:
        _ = self.counts._unsafe_mut_pointer()[].pulls.fetch_add(1)
        if self.counts.value().ready.load() == 0:
            try:
                context._arm_wake(self.wake)
            except error:
                return Exit[PreparedChunk[Int], Int].failure(
                    FailureReason[Int].expected(-error.code)
                )
            return None
        if self.emitted:
            return Exit[PreparedChunk[Int], Int].success(
                PreparedChunk[Int].end()
            )
        self.emitted = True
        try:
            return Exit[PreparedChunk[Int], Int].success(
                PreparedChunk[Int].values(self.pool.try_checkout())
            )
        except error:
            return Exit[PreparedChunk[Int], Int].failure(
                FailureReason[Int].expected(capacity(error))
            )

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Int]]:
        _ = self.counts._unsafe_mut_pointer()[].closes.fetch_add(1)
        return Exit[NoneType, Int].success(None)


def pending_and_empty(
    plan: MemoryPlan, records: PreparedMemory, counts: SharedSlot[Counts]
) raises:
    var upstream = PreparedChunkPool[Int].prepare(plan, 1, 2)
    var destination = PreparedChunkPool[Int].prepare(plan, 1, 2)
    var input = RechunkPreparedBatches[Delayed, type_of(capacity)](
        Delayed(counts.try_clone(), upstream.try_clone(), None, False),
        destination.try_clone(),
        capacity,
    )
    var context = RunContext()
    context._wake = _RunWake.prepare(records)
    assert_false(Bool(input.poll_chunk(context)))
    assert_true(context._wake_armed)
    assert_equal(destination.usage().active, 1)
    counts._unsafe_mut_pointer()[].ready.store(1)
    var empty = success(present(input.poll_chunk(context)))
    assert_false(empty.is_end())
    var values = present(empty^.take_values())
    assert_equal(len(values), 0)
    _ = values^
    var end = success(present(input.poll_chunk(context)))
    assert_true(end.is_end())
    _ = success(present(input.poll_close(context)))
    assert_equal(counts.value().closes.load(), 1)
    counts._unsafe_mut_pointer()[].ready.store(0)
    var closing_pending = RechunkPreparedBatches[Delayed, type_of(capacity)](
        Delayed(counts.try_clone(), upstream.try_clone(), None, False),
        destination.try_clone(),
        capacity,
    )
    assert_false(Bool(closing_pending.poll_chunk(context)))
    assert_equal(destination.usage().active, 1)
    _ = success(present(closing_pending.poll_close(context)))
    assert_equal(destination.usage().active, 0)
    assert_equal(counts.value().closes.load(), 2)


@fieldwise_init
struct Env(HasMemory):
    var records: PreparedMemory
    var input: Optional[Flat]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.records


def make_flat(unused: NoneType, mut env: Env) -> Exit[Flat, Int]:
    return Exit[Flat, Int].success(env.input.take())


def singleton_collection(
    plan: MemoryPlan, records: PreparedMemory, counts: SharedSlot[Counts]
) raises:
    var upstream = PreparedChunkPool[Int].prepare(plan, 1, 4)
    var destination = PreparedChunkPool[Int].prepare(plan, 1, 2)
    var env = Env(
        records.try_clone(),
        Flat(
            Rechunked(
                IteratorBatch(
                    Numbers(counts.try_clone(), 1, 3),
                    upstream.try_clone(),
                    capacity,
                ),
                destination.try_clone(),
                capacity,
            )
        ),
    )
    var admission = StreamAdmission[Flat](records)
    var stream = success(admission^.start[NoneType, Env, make_flat](None, env))
    var output = records.reserve[_Buffer[Int, 3]]().initialize(
        _Buffer[Int, 3]()
    )
    var operation = CollectOperation[Flat, 3, False](stream^, output^)
    var context = RunContext()
    var result = operation.poll(context)
    while not result:
        result = operation.poll(context)
    var batch = success(result.take())
    assert_equal(len(batch), 3)
    assert_equal(present(batch.pop_front()), 1)
    assert_equal(present(batch.pop_front()), 2)
    assert_equal(present(batch.pop_front()), 3)


def main() raises:
    var plan = MemoryPlan(8 * 1024 * 1024)
    var records = PreparedMemory(64, 4096)
    var counts = (
        records.reserve[Counts]()
        .initialize(
            Counts(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
            )
        )
        .share()
    )
    iterator_admission(plan, counts)
    ordered_remainder(plan, counts)
    pending_and_empty(plan, records, counts)
    singleton_collection(plan, records, counts)
