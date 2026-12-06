"""Local-pointer input cannot enter retained GPU submission."""
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.computation import HasMemory
from effect.core.outcome import Outcome
from effect.runtime.gpu import GPUWork, GPUProvider, GPUError, HasGPU, submit
from max.gpu.host import DeviceContext


@fieldwise_init
struct Environment(HasGPU, HasMemory):
    var frames: PreparedMemory
    var selected: GPUProvider

    def gpu(ref self) -> ref[self] GPUProvider:
        return self.selected

    def gpu_memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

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


def factory[
    origin: ImmOrigin
](
    input: Pointer[Int, origin], mut env: Environment
) raises MemoryError -> Outcome[Work, Int]:
    return Outcome[Work, Int].success(Work())


def on_gpu(error: GPUError) -> Int:
    return error.code


def on_memory(error: MemoryError) -> Int:
    return error.code


def main() raises:
    var construction = PreparedMemory(4, 1024)
    var local = 7
    var input = Pointer(to=local).as_imm()
    comptime C = type_of(input)
    # expected-error: stored capture contains a borrowed reference
    var recipe = submit[
        C, Work, Environment, factory[C.origin], on_gpu, on_memory
    ](input, 0, construction)
    _ = recipe^
