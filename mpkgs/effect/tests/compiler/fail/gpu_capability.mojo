"""Public GPU submit requires the environment's GPU capability."""
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.computation import HasMemory
from effect.core.outcome import Outcome
from effect.runtime.gpu import GPUWork, GPUProvider, GPUError, HasGPU, submit
from max.gpu.host import DeviceContext


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


struct Work(GPUWork):
    comptime A = Int
    comptime E = Int

    def __init__(out self):
        pass

    def enqueue(mut self, context: DeviceContext[]) raises:
        pass

    def finish(mut self) -> Outcome[Int, Int]:
        return Outcome[Int, Int].success(1)


def factory(
    input: Int, mut env: Environment
) raises MemoryError -> Outcome[Work, Int]:
    return Outcome[Work, Int].success(Work())


def on_gpu(error: GPUError) -> Int:
    return error.code


def on_memory(error: MemoryError) -> Int:
    return error.code


def main() raises:
    var construction = PreparedMemory(4, 1024)
    # expected-error: parameter 'R' has 'HasGPU' type
    var recipe = submit[Int, Work, Environment, factory, on_gpu, on_memory](
        0, 0, construction
    )
    _ = recipe^
