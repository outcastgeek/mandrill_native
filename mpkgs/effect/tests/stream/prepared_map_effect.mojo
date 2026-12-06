"""Serial prepared batches execute real pending Effects in their selected R."""
from std.atomic import Atomic
from std.testing import assert_equal, assert_false, assert_true
from prepared_chunk_flow import Numbers, Counts, success, present, error_code
from effect.core.computation import Effect, HasMemory, Exit
from effect.core.outcome import Outcome, FailureReason, Refusal, CleanupRecord
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    SharedSlot,
)
from effect.runtime.poll import PendingOperation, RunContext
from effect.stream.prepared_chunks.storage import PreparedChunkPool
from effect.stream.prepared_chunks.protocol import PreparedChunk
from effect.stream.prepared_chunks.iterator import PreparedBatchIterator
from effect.stream.prepared_chunks.map import MapPreparedBatches
from effect.stream.prepared_chunks.effect_transform import EffectBatchTransform


@fieldwise_init
struct MappingCounts(Movable):
    var started: Atomic[Int64]
    var active: Atomic[Int64]
    var overlap: Atomic[Int64]
    var order: Atomic[Int64]


@fieldwise_init
struct Env(HasMemory):
    var work: PreparedMemory
    var recipes: PreparedMemory
    var counts: SharedSlot[MappingCounts]
    var fail_at: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work


def capacity(error: MemoryError) -> Int:
    return -error.code


@fieldwise_init
struct PendingMap(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var input: Int
    var counts: Optional[SharedSlot[MappingCounts]]
    var fail_at: Int
    var polled: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        if not self.counts:
            return Outcome[Int, Self.E].failure(
                Self.E.refused(Refusal(0, 0, 0, MemoryError.OwnerLimit))
            )
        if not self.polled:
            self.polled = True
            return None
        _ = self.counts.value()._unsafe_mut_pointer()[].active.fetch_sub(1)
        if context.interrupted():
            return Outcome[Int, Self.E].failure(Self.E.interrupted())
        if self.input == self.fail_at:
            return Outcome[Int, Self.E].failure(Self.E.expected(701))
        return Outcome[Int, Self.E].success(self.input * 10)

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .interrupted()


def pending(input: Int, mut env: Env) -> PendingMap:
    try:
        var counts = env.counts.try_clone()
        var pointer = counts._unsafe_mut_pointer()
        if pointer[].active.fetch_add(1) != 0:
            pointer[].overlap.store(1)
        _ = pointer[].started.fetch_add(1)
        pointer[].order.store(pointer[].order.load() * 10 + Int64(input))
        return PendingMap(input, counts^, env.fail_at, False)
    except:
        return PendingMap(input, None, env.fail_at, False)


def transform(var input: Int, mut env: Env) -> Effect[Int, Int, Env]:
    return Effect[Int, Int, Env].pending_reason[
        Int, PendingMap, pending, capacity
    ](input, env.recipes)


comptime Source = PreparedBatchIterator[Numbers, Int, type_of(capacity)]
comptime Transform = EffectBatchTransform[Int, Int, Int, Env, transform]
comptime Mapped = MapPreparedBatches[Source, Transform, type_of(capacity)]


def verify(fail_at: Int, recipe_slots: Int) raises:
    var plan = MemoryPlan(1024 * 1024)
    var records = PreparedMemory(2, 512)
    var source_counts = (
        records.reserve[Counts]()
        .initialize(
            Counts(
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
            )
        )
        .share()
    )
    var counts = (
        records.reserve[MappingCounts]()
        .initialize(
            MappingCounts(
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
            )
        )
        .share()
    )
    var work = PreparedMemory(32, 8192)
    var recipes = PreparedMemory(recipe_slots, 8192)
    var closing = PreparedMemory(2, 8192)
    var source_pool = PreparedChunkPool[Int].prepare(plan, 1, 3)
    var destination = PreparedChunkPool[Int].prepare(plan, 1, 3)
    var source = Source(
        Numbers(source_counts.try_clone(), 1, 3),
        source_pool.try_clone(),
        capacity,
    )
    var mapper = Transform(
        Env(work.try_clone(), recipes.try_clone(), counts.try_clone(), fail_at)
    )
    var mapped = Mapped.prepare(
        source^, destination.try_clone(), mapper^, capacity, closing
    )
    assert_equal(counts.value().started.load(), Int64(0))
    var context = RunContext()
    var ready: Optional[Exit[PreparedChunk[Int], Int]] = None
    var observed_pending = False
    for _ in range(64):
        ready = mapped.poll_chunk(context)
        if ready:
            break
        observed_pending = True
    assert_true(Bool(ready))
    assert_equal(counts.value().overlap.load(), Int64(0))
    assert_equal(counts.value().active.load(), Int64(0))
    if recipe_slots == 0:
        assert_equal(error_code(ready.take()), -MemoryError.NoSlot)
        assert_equal(counts.value().started.load(), Int64(0))
        assert_equal(recipes.usage().active, 0)
    elif fail_at:
        assert_equal(error_code(ready.take()), 701)
        assert_true(observed_pending)
        assert_equal(counts.value().started.load(), Int64(2))
        assert_equal(counts.value().order.load(), Int64(12))
    else:
        var chunk = success(ready.take())
        var values = present(chunk^.take_values())
        assert_true(observed_pending)
        assert_equal(len(values), 3)
        assert_equal(present(values.pop_front()), 10)
        assert_equal(present(values.pop_front()), 20)
        assert_equal(present(values.pop_front()), 30)
        assert_equal(counts.value().started.load(), Int64(3))
        assert_equal(counts.value().order.load(), Int64(123))
        _ = values^
    var closed: Optional[Exit[NoneType, Int]] = None
    for _ in range(64):
        closed = mapped.poll_close(context)
        if closed:
            break
    assert_true(Bool(closed))
    _ = success(closed.take())
    _ = mapped^
    assert_equal(work.usage().active, 0)
    assert_equal(recipes.usage().active, 0)
    assert_equal(closing.usage().active, 0)
    assert_equal(source_pool.usage().active, 0)
    assert_equal(destination.usage().active, 0)
    _ = counts^
    _ = source_counts^
    assert_equal(records.usage().active, 0)


def main() raises:
    verify(0, 8)
    verify(2, 8)
    verify(0, 0)
