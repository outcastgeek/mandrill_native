"""A scheduled future must return the declared Outcome[B, E]."""
from effect.core.computation import Exit, HasMemory
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.max_cpu import MAXCPUProvider, HasMAXTaskProvider
from effect.runtime.native_context import FutureFactory, FutureContext
from effect.runtime.prepared_protocol import Ready
from effect.runtime.prepared_graph import bind_scheduled
from std.builtin._coroutine import Coroutine


@fieldwise_init
struct Services(HasMAXTaskProvider, HasMemory):
    comptime task_width = 1
    var frames: PreparedMemory
    var provider: MAXCPUProvider[1]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def task_provider(ref self) -> ref[self] MAXCPUProvider[1]:
        return self.provider


__async def completed(value: Int) -> Outcome[Int, String]:
    return .success(value)


@fieldwise_init
struct Future(FutureFactory):
    comptime Value = Outcome[Int, String]
    comptime Environment = Services
    var value: Int

    def make(
        ref self, ref environment: Services, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, environment, context)._mlir_origin
    ]:
        return completed(self.value)


def predecessor(var value: Int, mut environment: Services) -> Exit[Int, Int]:
    return .success(value)


comptime Left = Ready[Int, Int, Int, Services, predecessor]


def project(environment: Services) raises MemoryError -> Services:
    return Services(
        environment.frames.try_clone(), environment.provider.try_clone()
    )


def pool(environment: Services) raises MemoryError -> PreparedMemory:
    return environment.memory().try_clone()


def on_capacity(error: MemoryError) -> Int:
    return error.code


def factory(var capture: Int, var value: Int) -> Future:
    return Future(capture + value)


def main():
    var left = Left(7)
    # B and R agree; only the future's Outcome error arm is String, not Int.
    # expected-error: prepared scheduled future value must equal Outcome[B, E]
    var recipe = bind_scheduled[
        Left,
        Int,
        Int,
        Services,
        Int,
        Future,
        project,
        pool,
        factory,
        on_capacity,
    ](left^, 1)
    _ = recipe^
