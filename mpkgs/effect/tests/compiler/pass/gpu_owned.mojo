"""Public submit retains move-only roles and lowers a portable kernel."""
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


@fieldwise_init
struct Capture(Movable):
    var input: Int


@fieldwise_init
struct Result(Movable):
    var value: Int


@fieldwise_init
struct Domain(Movable):
    var code: Int


def portable_kernel():
    pass


struct Work(GPUWork):
    comptime A = Result
    comptime E = Domain
    var result: Optional[Result]

    def __init__(out self, var result: Result):
        self.result = result^

    def enqueue(mut self, context: DeviceContext[]) raises:
        context.enqueue_function[portable_kernel](grid_dim=1, block_dim=1)

    def finish(mut self) -> Outcome[Result, Domain]:
        return Outcome[Result, Domain].success(self.result.take())


def factory(
    input: Capture, mut env: Environment
) raises MemoryError -> Outcome[Work, Domain]:
    return Outcome[Work, Domain].success(Work(Result(input.input)))


def on_gpu(error: GPUError) -> Domain:
    return Domain(error.code)


def on_memory(error: MemoryError) -> Domain:
    return Domain(error.code)


def main() raises:
    comptime assert not conforms_to(Capture, Copyable)
    comptime assert not conforms_to(Work, Copyable)
    comptime assert not conforms_to(Result, Copyable)
    comptime assert not conforms_to(Domain, Copyable)
    var construction = PreparedMemory(8, 4096)
    var recipe = submit[Capture, Work, Environment, factory, on_gpu, on_memory](
        Capture(42), 0, construction
    )
    _ = recipe^
