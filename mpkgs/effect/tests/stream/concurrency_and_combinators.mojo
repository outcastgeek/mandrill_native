"""Scoped Stream combinators, concurrency (buffer/merge), and StreamBodyMemory tests."""
from max.gpu.host import DeviceContext
from std.testing import assert_equal, assert_true
from effect import (
    Effect,
    EffectConstruction,
    Exit,
    HasMemory,
    Outcome,
    FailurePolicy,
    FailureReason,
    PrimaryOutcome,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    MemoryError,
    PreparedCleanupPool,
    PreparedCleanupConfig,
    PreparedPanicPool,
    PreparedPanicConfig,
    PanicMessageOverflow,
    PreparedChunkPool,
    PreparedChunkValues,
    Chunk,
    ChunkIntoIter,
    Stream,
    StreamReader,
    from_iterable,
    OwnedStreamIterator,
    StreamBufferOptions,
    StreamBodyMemory,
    StreamContext,
    StreamBodyProducer,
    stream_from_body,
    MAXCPUProvider,
    HasMAXTaskProvider,
)
from effect.memory.frames import RunFrames
from effect.runtime.poll import RunContext
from effect.runtime.shared_fork import HasTaskEnvironment
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.scope.shared import SharedScope


@fieldwise_init
struct InnerEnv(HasMemory):
    var storage: PreparedMemory
    var factor: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


@fieldwise_init
struct TaskEnv(HasMAXTaskProvider, HasTaskEnvironment):
    comptime task_width = 2
    var storage: PreparedMemory
    var provider: MAXCPUProvider[2]
    var factor: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.provider

    def task_environment(self) raises MemoryError -> Self:
        return Self(
            self.storage.try_clone(), self.provider.try_clone(), self.factor
        )


def mem_err(error: MemoryError) -> Int:
    return error.code


struct IntPolicy(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return reason.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -2

    def defect(self, var reason: Defect) -> Int:
        return -3

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -4


@fieldwise_init
struct RangeIter(OwnedStreamIterator):
    comptime Item = Int
    var cur: Int
    var stop: Int

    def next(mut self) -> Optional[Int]:
        if self.cur >= self.stop:
            return None
        var v = self.cur
        self.cur += 1
        return v


def make_range(bounds: Tuple[Int, Int]) -> RangeIter:
    return RangeIter(bounds[0], bounds[1])


def double_item(
    unused: NoneType,
    var value: Int,
    construction: EffectConstruction[Int, TaskEnv],
) -> Effect[Int, Int, TaskEnv]:
    return Effect[Int, Int, TaskEnv].from_result_once_with_storage(
        construction, .success(value * 2)
    )


def project_inner(
    unused: NoneType, outer: TaskEnv
) raises MemoryError -> InnerEnv:
    return InnerEnv(outer.storage.try_clone(), outer.factor)


def record_sum(
    acc: PreparedMemory,
    var value: Int,
    construction: EffectConstruction[Int, TaskEnv],
) -> Effect[NoneType, Int, TaskEnv]:
    return Effect[NoneType, Int, TaskEnv].from_result_once_with_storage(
        construction, .success(None)
    )


@fieldwise_init
struct CounterBody(StreamBodyProducer):
    comptime Item = Int
    comptime Error = Int
    comptime Environment = TaskEnv
    var next_val: Int
    var stop: Int

    def step(
        mut self,
        mut ctx: StreamContext[Int, Int, TaskEnv],
        mut env: TaskEnv,
        mut run_context: RunContext,
    ) -> Optional[Exit[Bool, Int]]:
        if not ctx.cooperate(run_context):
            return Exit[Bool, Int].failure(FailureReason[Int].interrupted())
        if self.next_val >= self.stop:
            return Exit[Bool, Int].success(False)
        try:
            ctx.emit(self.next_val)
            self.next_val += 1
            return Exit[Bool, Int].success(self.next_val < self.stop)
        except error:
            return Exit[Bool, Int].failure(
                FailureReason[Int].expected(error.code)
            )


def make_body(limit: Int) -> CounterBody:
    return CounterBody(1, limit)


@fieldwise_init
struct ErrTag(Movable):
    var code: Int


def err_tag_mem(error: MemoryError) -> ErrTag:
    return ErrTag(error.code)


@fieldwise_init
struct MapIntToTag(Movable, def(var Int) -> ErrTag):
    def __call__(self, var error: Int) -> ErrTag:
        return ErrTag(error + 100)


struct TagPolicy(FailurePolicy):
    comptime E = ErrTag

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> ErrTag:
        return ErrTag(reason.code)

    def interruption(self) -> ErrTag:
        return ErrTag(-1)

    def provider_failure(self, reason: ProviderFailure) -> ErrTag:
        return ErrTag(-2)

    def defect(self, var reason: Defect) -> ErrTag:
        return ErrTag(-3)

    def finalization(self, var reason: Finalization[ErrTag]) -> ErrTag:
        return ErrTag(-4)


def main() raises:
    # 1. StreamBufferOptions validation
    var invalid = False
    try:
        _ = StreamBufferOptions(0, 1)
    except error:
        invalid = error.code == MemoryError.InvalidLayout
    assert_true(invalid)
    var opts = StreamBufferOptions(4, 2)
    assert_equal(opts.capacity, 4)
    assert_equal(opts.pull_batch, 2)

    # 2. ChunkIntoIter
    var c = Chunk[Int].one(7)
    var it = c^.into_iter()
    assert_equal(len(it), 1)
    var first = it.next()
    assert_equal(first.take(), 7)
    assert_equal(len(it), 0)

    # 3. Prepare R-governed storage
    var plan = MemoryPlan(4 * 1024 * 1024)
    var work = PreparedMemory(512, 16384)
    var recipes = PreparedMemory(512, 16384)
    var cleanup_mem = PreparedMemory(64, 8192)
    var cleanup_pool = PreparedCleanupPool[Int].prepare(plan, 16, 4)
    var cleanup = PreparedCleanupConfig[Int].new(
        cleanup_pool^, cleanup_mem.try_clone()
    )
    var tag_cleanup_pool = PreparedCleanupPool[ErrTag].prepare(plan, 16, 4)
    var tag_cleanup = PreparedCleanupConfig[ErrTag].new(
        tag_cleanup_pool^, cleanup_mem.try_clone()
    )
    var scopes = (
        PreparedScopePool[Int]
        .prepare(plan, 8, PreparedScopeLimits(8, 2), work.try_clone())
        .with_cleanup(cleanup.try_clone())
    )
    var frames = RunFrames(work.try_clone(), cleanup_mem.try_clone())
    var execution = PreparedScopedExecution[Int].try_new(scopes, frames)
    var out_pool = PreparedChunkPool[Int].prepare(plan, 8, 16)
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var provider = MAXCPUProvider[2](contexts^, work)
    var env = TaskEnv(work.try_clone(), provider^, 3)
    var construction = EffectConstruction[Int, TaskEnv](
        recipes.try_clone(), mem_err
    )

    # 4. from_iterable -> map_effect -> run_collect
    var s1 = from_iterable[
        RangeIter, Tuple[Int, Int], Int, TaskEnv, make_range
    ](construction, (1, 4))
    var s2 = s1^.map_effect[Int, NoneType, double_item](None, construction)
    var collected = (
        s2.run_collect(construction, execution, out_pool)
        .run(env, IntPolicy())
        .take()
    )
    assert_equal(len(collected), 3)
    var total = 0
    var c_it = collected^.into_iter()
    while True:
        var next = c_it.next()
        if not next:
            break
        total += next.take()
    assert_equal(total, 12)

    # 5. provide_some
    var inner_construction = EffectConstruction[Int, InnerEnv](
        recipes.try_clone(), mem_err
    )
    var inner_stream = from_iterable[
        RangeIter, Tuple[Int, Int], Int, InnerEnv, make_range
    ](inner_construction, (10, 12))
    var outer_stream = inner_stream^.provide_some[
        TaskEnv, NoneType, project_inner
    ](None, construction)
    var projected = (
        outer_stream.run_collect(construction, execution, out_pool)
        .run(env, IntPolicy())
        .take()
    )
    assert_equal(len(projected), 2)
    _ = projected^

    # 6. map_error
    var tag_construction = EffectConstruction[ErrTag, TaskEnv](
        recipes.try_clone(), err_tag_mem
    )
    var tag_scopes = (
        PreparedScopePool[ErrTag]
        .prepare(plan, 4, PreparedScopeLimits(8, 2), work.try_clone())
        .with_cleanup(tag_cleanup.try_clone())
    )
    var tag_exec = PreparedScopedExecution[ErrTag].try_new(tag_scopes, frames)
    var s_err = from_iterable[
        RangeIter, Tuple[Int, Int], Int, TaskEnv, make_range
    ](construction, (5, 7))
    var mapped_err = s_err^.map_error[ErrTag, MapIntToTag](
        construction, tag_construction, execution, tag_cleanup, MapIntToTag()
    )
    var mapped_exit = mapped_err.run_collect(
        tag_construction, tag_exec, out_pool
    ).run(env, TagPolicy())
    var mapped_collected: PreparedChunkValues[Int]
    try:
        mapped_collected = mapped_exit^.take()
    except err:
        raise Error("unexpected map_error failure", err.code)
    assert_equal(len(mapped_collected), 2)
    _ = mapped_collected^

    # 7. run_for_each
    var s_each = from_iterable[
        RangeIter, Tuple[Int, Int], Int, TaskEnv, make_range
    ](construction, (1, 3))
    _ = (
        s_each.run_for_each[PreparedMemory, record_sum](
            construction, execution, work.try_clone()
        )
        .run(env, IntPolicy())
        .take()
    )

    # 8. buffer & merge
    var left = from_iterable[
        RangeIter, Tuple[Int, Int], Int, TaskEnv, make_range
    ](construction, (1, 4))
    var buffered = left^.buffer(opts, construction)
    var buf_out = (
        buffered.run_collect(construction, execution, out_pool)
        .run(env, IntPolicy())
        .take()
    )
    assert_equal(len(buf_out), 3)
    _ = buf_out^

    var m_left = from_iterable[
        RangeIter, Tuple[Int, Int], Int, TaskEnv, make_range
    ](construction, (1, 3))
    var m_right = from_iterable[
        RangeIter, Tuple[Int, Int], Int, TaskEnv, make_range
    ](construction, (10, 12))
    var merged = m_left^.merge(m_right^, opts, construction)
    var m_out = (
        merged.run_collect(construction, execution, out_pool)
        .run(env, IntPolicy())
        .take()
    )
    assert_equal(len(m_out), 4)
    var m_sum = 0
    var m_it = m_out^.into_iter()
    while True:
        var next = m_it.next()
        if not next:
            break
        m_sum += next.take()
    assert_equal(m_sum, 24)

    # 9. StreamBodyMemory & StreamContext
    var panics = PreparedPanicPool.prepare(
        plan, PreparedPanicConfig(16, 128, PanicMessageOverflow.Summary)
    )
    var body_mem = StreamBodyMemory[Int, Int].from_pools(
        work.try_clone(),
        work.try_clone(),
        cleanup.try_clone(),
        scopes.try_clone(),
        panics^,
    )
    var body_stream = stream_from_body[CounterBody, Int, make_body](
        body_mem, 4, construction
    )
    var body_out = (
        body_stream.run_collect(construction, execution, out_pool)
        .run(env, IntPolicy())
        .take()
    )
    assert_equal(len(body_out), 3)
    _ = body_out^
