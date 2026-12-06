"""Concurrent buffered and merged scoped streams collected into R-owned storage."""
from max.gpu.host import DeviceContext
from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    MemoryPlan,
    PreparedMemory,
    MemoryError,
    PreparedCleanupPool,
    PreparedCleanupConfig,
    PreparedChunkPool,
    Stream,
    OwnedStreamIterator,
    StreamBufferOptions,
    from_iterable,
    MAXCPUProvider,
    HasMAXTaskProvider,
)
from effect.memory.frames import RunFrames
from effect.runtime.shared_fork import HasTaskEnvironment
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution


@fieldwise_init
struct Application(HasMAXTaskProvider, HasTaskEnvironment):
    comptime task_width = 4
    var storage: PreparedMemory
    var provider: MAXCPUProvider[4]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def task_provider(ref self) -> ref[self] MAXCPUProvider[4]:
        return self.provider

    def task_environment(self) raises MemoryError -> Self:
        return Self(self.storage.try_clone(), self.provider.try_clone())


def capacity(error: MemoryError) -> Int:
    return error.code


struct Errors(FailurePolicy):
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
struct SeqIter(OwnedStreamIterator):
    comptime Item = Int
    var cur: Int
    var end: Int

    def next(mut self) -> Optional[Int]:
        if self.cur >= self.end:
            return None
        var v = self.cur
        self.cur += 1
        return v


def make_seq(bounds: Tuple[Int, Int]) -> SeqIter:
    return SeqIter(bounds[0], bounds[1])


def scale_item(
    factor: Int,
    var value: Int,
    construction: EffectConstruction[Int, Application],
) -> Effect[Int, Int, Application]:
    return Effect[Int, Int, Application].from_result_once_with_storage(
        construction, .success(value * factor)
    )


def main() raises:
    var plan = MemoryPlan(4 * 1024 * 1024)
    var work = PreparedMemory(512, 16384)
    var recipes = PreparedMemory(512, 16384)
    var cleanup_mem = PreparedMemory(64, 8192)
    var cleanup_pool = PreparedCleanupPool[Int].prepare(plan, 16, 4)
    var cleanup = PreparedCleanupConfig[Int].new(
        cleanup_pool^, cleanup_mem.try_clone()
    )
    var scopes = (
        PreparedScopePool[Int]
        .prepare(plan, 8, PreparedScopeLimits(8, 2), work.try_clone())
        .with_cleanup(cleanup.try_clone())
    )
    var frames = RunFrames(work.try_clone(), cleanup_mem^)
    var execution = PreparedScopedExecution[Int].try_new(scopes, frames)
    var output = PreparedChunkPool[Int].prepare(plan, 4, 16)
    var construction = EffectConstruction[Int, Application](recipes^, capacity)
    var contexts: Array[DeviceContext.CPU, 4] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var app = Application(work.try_clone(), MAXCPUProvider[4](contexts^, work))

    var options = StreamBufferOptions(4, 2)
    var left = from_iterable[
        SeqIter, Tuple[Int, Int], Int, Application, make_seq
    ](construction, (1, 4))
    var scaled = left^.map_effect[Int, Int, scale_item](
        10, construction
    ).buffer(options, construction)
    var right = from_iterable[
        SeqIter, Tuple[Int, Int], Int, Application, make_seq
    ](construction, (100, 103))
    var merged = scaled^.merge(right^, options, construction)
    var values = (
        merged.run_collect(construction, execution, output)
        .run(app, Errors())
        .take()
    )
    var total = 0
    var it = values^.into_iter()
    while True:
        var next = it.next()
        if not next:
            break
        total += next.take()
    print("merged total:", total)
