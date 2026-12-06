"""Selected cancellation preserves accepted Effect cleanup and contextual R."""
from std.atomic import Atomic
from std.testing import assert_equal, assert_false, assert_true
from prepared_chunk_flow import Numbers, Counts, success
from prepared_map_effect import capacity
from effect.core.computation import Effect, Exit, HasMemory
from effect.core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    CleanupFailure,
    Defect,
    Refusal,
    ProviderFailure,
)
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    SharedSlot,
)
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.native_context import FutureContext, FutureCancellation
from effect.runtime.trace import TraceContext, SharedAnnotations, SpanId
from effect.scope.finalization import ensuring
from effect.stream.prepared_chunks.storage import PreparedChunkPool
from effect.stream.prepared_chunks.protocol import PreparedChunk
from effect.stream.prepared_chunks.iterator import PreparedBatchIterator
from effect.stream.prepared_chunks.map import MapPreparedBatches
from effect.stream.prepared_chunks.effect_transform import EffectBatchTransform
from effect.stream.prepared_chunks.context import ContextualPreparedBatches


@fieldwise_init
struct Facts(Movable):
    var body_polls: Atomic[Int64]
    var finalized: Atomic[Int64]
    var mismatches: Atomic[Int64]


def inspect_context(
    context: RunContext,
    work: PreparedMemory,
    cleanup: PreparedMemory,
    facts: SharedSlot[Facts],
):
    var matches = False
    try:
        var selected_work = context.work_memory(work)
        var selected_cleanup = context.cleanup_memory(cleanup)
        matches = selected_work.same_backing(
            work
        ) and selected_cleanup.same_backing(cleanup)
    except:
        matches = False
    var traced = False
    if case .some(text) = context.trace.span_text():
        traced = text == "000000000000002a"
    if not matches or not traced:
        _ = facts._unsafe_mut_pointer()[].mismatches.fetch_add(1)


@fieldwise_init
struct Env(HasMemory):
    var fallback: PreparedMemory
    var recipes: PreparedMemory
    var work: PreparedMemory
    var cleanup: PreparedMemory
    var facts: SharedSlot[Facts]
    var selected: FutureCancellation
    var request_on_failure: Bool

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.fallback


@fieldwise_init
struct PendingFailure(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var facts: Optional[SharedSlot[Facts]]
    var work: Optional[PreparedMemory]
    var cleanup: Optional[PreparedMemory]
    var selected: Optional[FutureCancellation]
    var request_on_failure: Bool
    var pending: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Int, Self.E]]:
        if not self.facts:
            return Outcome[Int, Self.E].failure(Self.E.expected(-77))
        inspect_context(
            context, self.work.value(), self.cleanup.value(), self.facts.value()
        )
        _ = self.facts.value()._unsafe_mut_pointer()[].body_polls.fetch_add(1)
        if not self.pending:
            self.pending = True
            return None
        if self.request_on_failure:
            self.selected.value().request()
        return Outcome[Int, Self.E].failure(Self.E.expected(7))

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .interrupted()


def pending(input: Int, mut env: Env) -> PendingFailure:
    try:
        return PendingFailure(
            env.facts.try_clone(),
            env.work.try_clone(),
            env.cleanup.try_clone(),
            env.selected.try_clone(),
            env.request_on_failure,
            False,
        )
    except:
        return PendingFailure(None, None, None, None, False, False)


def finalize(
    input: NoneType, mut env: Env, mut context: RunContext
) -> Exit[NoneType, Int]:
    # Existing ensuring directs finalizer work into selected cleanup storage.
    inspect_context(context, env.cleanup, env.cleanup, env.facts)
    _ = env.facts._unsafe_mut_pointer()[].finalized.fetch_add(1)
    return Exit[NoneType, Int].failure(FailureReason[Int].expected(9))


def transform(var input: Int, mut env: Env) -> Effect[Int, Int, Env]:
    var body = Effect[Int, Int, Env].pending_reason[
        Int, PendingFailure, pending, capacity
    ](input, env.recipes)
    var cleanup = Effect[NoneType, Int, Env].leaf_context[
        NoneType, finalize, capacity
    ](None, env.recipes)
    return ensuring[Int, Int, Env, capacity](body^, cleanup^, env.recipes)


comptime Source = PreparedBatchIterator[Numbers, Int, type_of(capacity)]
comptime Transform = EffectBatchTransform[Int, Int, Int, Env, transform]
comptime Mapped = MapPreparedBatches[Source, Transform, type_of(capacity)]
comptime Contextual = ContextualPreparedBatches[Mapped]


def primary_code(primary: PrimaryOutcome[Int]) -> Int:
    return primary.visit(
        lambda () -> Int: 0,
        lambda (error: Int) -> Int: error,
        lambda (error: Defect) -> Int: -2,
        lambda () -> Int: -1,
        lambda (error: Refusal) -> Int: -3,
        lambda (error: ProviderFailure) -> Int: -4,
    )


def summarize(
    var result: Exit[PreparedChunk[Int], Int]
) raises -> Tuple[Int, Int]:
    try:
        _ = result^.take()
    except reason:
        try:
            var primary = reason^.into_primary()
            return primary_code(primary), 0
        except compound:
            var ordered = 0

            def inspect(cleanup: CleanupFailure[Int]) {mut ordered}:
                var code = cleanup.visit(
                    lambda (error: Int) -> Int: error,
                    lambda (error: Defect) -> Int: -2,
                    lambda () -> Int: -1,
                    lambda (error: Refusal) -> Int: -3,
                    lambda (error: ProviderFailure) -> Int: -4,
                )
                ordered = ordered * 10 + code

            compound.cleanups.visit(inspect)
            return primary_code(compound.primary), ordered
    raise Error("expected contextual Effect failure")


def verify(request_on_failure: Bool) raises:
    var plan = MemoryPlan(1024 * 1024)
    var records = PreparedMemory(2, 512)
    var facts = (
        records.reserve[Facts]()
        .initialize(Facts(Atomic[Int64](0), Atomic[Int64](0), Atomic[Int64](0)))
        .share()
    )
    var counts = (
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
    var work = PreparedMemory(64, 8192)
    var cleanup = PreparedMemory(32, 8192)
    var recipes = PreparedMemory(24, 8192)
    var fallback = PreparedMemory(0, 8192)
    var seed = RunContext()
    seed.trace = TraceContext(SharedAnnotations(), SpanId.from_u64(42))
    seed._cleanup_frames = cleanup.try_clone()
    var selected = FutureContext._prepare(seed, work)
    var request = selected.cancellation.try_clone()
    var source_pool = PreparedChunkPool[Int].prepare(plan, 1, 1)
    var destination = PreparedChunkPool[Int].prepare(plan, 1, 1)
    var source = Source(
        Numbers(counts.try_clone(), 1, 1), source_pool.try_clone(), capacity
    )
    var mapper = Transform(
        Env(
            fallback.try_clone(),
            recipes.try_clone(),
            work.try_clone(),
            cleanup.try_clone(),
            facts.try_clone(),
            selected.cancellation.try_clone(),
            request_on_failure,
        )
    )
    var mapped = Mapped.prepare(
        source^, destination.try_clone(), mapper^, capacity, cleanup
    )
    var contextual = Contextual.prepare(mapped^, selected^)
    var caller = RunContext()
    var ready: Optional[Exit[PreparedChunk[Int], Int]] = None
    for _ in range(64):
        ready = contextual.poll_chunk(caller)
        if facts.value().body_polls.load() != 0 or ready:
            break
    assert_false(Bool(ready))
    assert_equal(facts.value().body_polls.load(), Int64(1))
    assert_equal(facts.value().finalized.load(), Int64(0))
    if not request_on_failure:
        request.request()
    for _ in range(64):
        ready = contextual.poll_chunk(caller)
        if ready:
            break
    assert_true(Bool(ready))
    var primary, ordered = summarize(ready.take())
    assert_equal(primary, 7 if request_on_failure else -1)
    assert_equal(ordered, 9 if request_on_failure else 79)
    assert_equal(facts.value().finalized.load(), Int64(1))
    assert_equal(facts.value().mismatches.load(), Int64(0))
    assert_false(caller.interrupted())
    assert_false(Bool(caller.trace.span_text()))
    var later = contextual.poll_chunk(caller)
    assert_true(Bool(later))
    var later_primary, later_cleanup = summarize(later.take())
    assert_equal(later_primary, -1)
    assert_equal(later_cleanup, 0)
    var closed: Optional[Exit[NoneType, Int]] = None
    for _ in range(64):
        closed = contextual.poll_close(caller)
        if closed:
            break
    assert_true(Bool(closed))
    _ = success(closed.take())
    assert_equal(facts.value().finalized.load(), Int64(1))
    assert_equal(fallback.usage().attempts, 0)
    _ = contextual^
    _ = request^
    _ = seed^
    assert_equal(work.usage().active, 0)
    assert_equal(cleanup.usage().active, 0)
    assert_equal(recipes.usage().active, 0)
    assert_equal(source_pool.usage().active, 0)
    assert_equal(destination.usage().active, 0)
    _ = facts^
    _ = counts^
    assert_equal(records.usage().active, 0)


def main() raises:
    verify(False)
    verify(True)
