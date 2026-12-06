"""Compile consumer of a snapshot-owning, genuinely suspending native update."""
from effect.concurrent.synchronized_native import modify_synchronized_ref_native
from effect.concurrent.synchronized_effect import HasSynchronizedRef
from effect.concurrent.synchronized_ref import (
    SynchronizedRef,
    SynchronizedRefError,
    Snapshot,
)
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.native_context import (
    FutureFactory,
    FutureContext,
    FutureCancellation,
)
from effect.runtime.wake import _schedule_resume
from std.builtin._coroutine import Coroutine, _suspend_async


@fieldwise_init
struct Environment(HasSynchronizedRef):
    comptime Value = Int
    var frames: PreparedMemory
    var cell: SynchronizedRef[Int]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def synchronized_ref(ref self) -> ref[self] SynchronizedRef[Int]:
        return self.cell


def inspect(value: Int) -> Int:
    return value


__async def update(
    snapshot: Snapshot[Int], cancellation: FutureCancellation
) -> Outcome[Tuple[Int, Int], Int]:
    _suspend_async(_schedule_resume)
    if cancellation.is_requested():
        return .failure(91)
    var previous = snapshot.with_now(inspect)
    return .success((previous, previous + 1))


@fieldwise_init
struct UpdateFactory(FutureFactory):
    comptime Environment = Environment
    comptime Value = Outcome[Tuple[Int, Int], Int]
    var snapshot: Snapshot[Int]

    def make(
        ref self, ref environment: Environment, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, environment, context)._mlir_origin
    ]:
        return update(self.snapshot, context.cancellation)


def factory(
    var snapshot: Snapshot[Int], mut environment: Environment
) -> UpdateFactory:
    return UpdateFactory(snapshot^)


def memory_error(error: MemoryError) -> Int:
    return error.code


def synchronized_error(error: SynchronizedRefError) -> Int:
    return error.code


def main() raises:
    var construction = PreparedMemory(8, 65536)
    var recipe = modify_synchronized_ref_native[
        Environment,
        Int,
        Int,
        UpdateFactory,
        factory,
        synchronized_error,
        memory_error,
    ](construction)
    _ = recipe^
