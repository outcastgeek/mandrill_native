"""Reuse an effectful fold sink over freshly opened, scoped cold readers."""
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory import (
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    MemoryError,
)
from effect.memory.frames import RunFrames
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from effect.concurrent.reference import AtomicRef
from effect.scope.shared import SharedScope
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.stream.cold import Chunk, Stream, EffectStreamReader
from effect.stream.sinks.consumers import fold_sink, collect_sink


struct Recipes:
    pass


struct Work:
    pass


struct Cleanup:
    pass


@fieldwise_init
struct Application(HasMemory):
    var storage: PreparedMemory
    var additions: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage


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


def next_chunk(next_number: Int) -> Tuple[Chunk[Int], Int]:
    if next_number > 3:
        return Chunk[Int].end(), next_number
    return Chunk[Int].one(next_number), next_number + 1


@fieldwise_init
struct Numbers(EffectStreamReader):
    comptime Item = Int
    comptime Error = Int
    comptime Environment = Application
    var cursor: AtomicRef[Int]

    @staticmethod
    def pull(
        cursor: AtomicRef[Int], mut application: Application
    ) -> Outcome[Chunk[Int], Int]:
        return .success(cursor.modify_now(next_chunk))

    @staticmethod
    def release(
        unused: NoneType, mut application: Application
    ) -> Outcome[NoneType, Int]:
        print("numbers reader closed")
        return .success(None)

    def read(
        self, construction: EffectConstruction[Int, Application]
    ) -> Effect[Chunk[Int], Int, Application]:
        try:
            return Effect[Chunk[Int], Int, Application]._leaf_with_storage[
                AtomicRef[Int], Self.pull
            ](construction, self.cursor.try_clone())
        except error:
            return .construction_refused(construction, error^)

    def close(
        self, construction: EffectConstruction[Int, Application]
    ) -> Effect[NoneType, Int, Application]:
        return Effect[NoneType, Int, Application]._leaf_with_storage[
            NoneType, Self.release
        ](construction, None)


def new_reader(
    unused: NoneType, mut application: Application
) -> Outcome[Numbers, Int]:
    var prepared = AtomicRef[Int].prepare(application.memory(), 1)
    try:
        return .success(Numbers(prepared^.take()))
    except refusal:
        return .failure(refusal.reason.code)


def open_numbers(
    unused: NoneType,
    var scope: SharedScope[Int],
    construction: EffectConstruction[Int, Application],
) -> Effect[Numbers, Int, Application]:
    # The factory runs once per scoped open, giving each invocation a fresh cursor.
    return Effect[Numbers, Int, Application]._leaf_with_storage[
        NoneType, new_reader
    ](construction, None)


def initial(unused: NoneType) -> Int:
    return 0


def add(
    input: Tuple[Int, Int], mut application: Application
) -> Outcome[Int, Int]:
    application.additions += 1
    return .success(input[0] + input[1])


def add_effect(
    unused: NoneType,
    var total: Int,
    var item: Int,
    construction: EffectConstruction[Int, Application],
) -> Effect[Int, Int, Application]:
    # Each item runs business work in the caller's R before the next pull.
    return Effect[Int, Int, Application]._leaf_with_storage[
        Tuple[Int, Int], add
    ](construction, (total, item))


def main() raises:
    var plan = MemoryPlan(64 * 1024 * 1024)
    var recipes = plan.partition(Partition[Recipes](512, 32768))
    var work = plan.partition(Partition[Work](256, 32768))
    var cleanup = plan.partition(Partition[Cleanup](128, 32768))
    var application = Application(
        recipes.select(RegionKey[Recipes]()).try_clone(), 0
    )
    var storage = EffectConstruction[Int, Application](
        application.memory().try_clone(), capacity
    )
    var frames = RunFrames(
        work.select(RegionKey[Work]()).try_clone(),
        cleanup.select(RegionKey[Cleanup]()).try_clone(),
    )
    var diagnostics = PreparedCleanupConfig[Int].new(
        PreparedCleanupPool[Int].prepare(plan, 8, 4),
        cleanup.select(RegionKey[Cleanup]()).try_clone(),
    )
    var scopes = (
        PreparedScopePool[Int]
        .prepare(plan, 1, PreparedScopeLimits(4, 0), application.memory())
        .with_cleanup(diagnostics^)
    )
    var execution = PreparedScopedExecution[Int].try_new(scopes, frames)
    var backing = plan^.seal()
    var stream = Stream[Int, Int, Application].from_effect_factory[
        Numbers, NoneType, open_numbers
    ](None, storage)
    var sum = fold_sink[
        Int, Int, Int, Application, NoneType, initial, add_effect
    ](None, storage)
    # One reusable sink, two fresh scoped readers; each result should be six.
    for _ in range(2):
        var summing = sum.run(storage, execution, stream.clone())
        var result = summing.run(application, Errors())
        try:
            print("sum:", result^.take())
        except error:
            raise Error(String(t"sum failed with code {error}"))
    var collecting = collect_sink[Int, Int, Application](
        Optional(4), storage
    ).run(storage, execution, stream.clone())
    var collected = collecting.run(application, Errors())
    try:
        var values = collected^.take()
        print("bounded collection owns items:", len(values))
        _ = values^
    except error:
        raise Error(String(t"collection failed with code {error}"))
    print("effectful additions:", application.additions)
    _ = backing^
