"""Reuse runtime-sized inputs with bounded MAX tasks and ordered results."""
from max.gpu.host import DeviceContext
from effect.core.computation import Effect, EffectConstruction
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
    SharedSlot,
)
from effect.memory.buffer import PreparedValues
from effect.memory.frames import RunFrames
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.runtime.max_cpu import MAXCPUProvider, HasMAXTaskProvider
from effect.runtime.shared_fork import HasTaskEnvironment
from effect.runtime.parallel import PositiveWidth
from effect import for_each_concurrent_shared


struct Recipes:
    pass


struct Work:
    pass


struct Cleanup:
    pass


@fieldwise_init
struct Application(HasMAXTaskProvider, HasTaskEnvironment):
    comptime task_width = 2
    var storage: PreparedMemory
    var provider: MAXCPUProvider[2]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.provider

    def task_environment(self) raises MemoryError -> Self:
        return Self(self.storage.try_clone(), self.provider.try_clone())


def project(application: Application) raises MemoryError -> Application:
    return application.task_environment()


def capacity(error: MemoryError) -> Int:
    return error.code


struct Errors(Copyable, FailurePolicy):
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


def multiply(
    input: Tuple[Int, Int], mut application: Application
) -> Outcome[Int, Int]:
    print("processing input on the selected task provider:", input[1])
    return .success(input[0] * input[1])


def transform(
    multiplier: Int, input: Int, storage: EffectConstruction[Int, Application]
) -> Effect[Int, Int, Application]:
    # Returning this cold Effect performs no business work during construction.
    return Effect[Int, Int, Application]._leaf_with_storage[
        Tuple[Int, Int], multiply
    ](storage, (multiplier, input))


def prepare_inputs(
    application: Application, count: Int
) raises MemoryError -> SharedSlot[PreparedValues[Int]]:
    # The buffer length comes from an ordinary runtime parameter, not an Array
    # dimension. Its shared owner allows several traversals over the same input.
    var values = PreparedValues[Int](application.memory(), count)
    for index in range(count):
        values.append(index + 1)
    return (
        application.memory()
        .reserve[PreparedValues[Int]]()
        .initialize(values^)
        .share()
    )


def main() raises:
    var plan = MemoryPlan(128 * 1024 * 1024)
    var recipes = plan.partition(Partition[Recipes](512, 32768))
    var work = plan.partition(Partition[Work](512, 32768))
    var cleanup = plan.partition(Partition[Cleanup](256, 32768))
    # These distinct authorities share the root allocation required by MAX
    # child startup; project retains Application.memory from that same plan.
    var memory = recipes.select(RegionKey[Recipes]()).try_clone()
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var application = Application(
        memory.try_clone(), MAXCPUProvider[2](contexts^, memory)
    )
    var storage = EffectConstruction[Int, Application](
        memory.try_clone(), capacity
    )
    var frames = RunFrames(
        work.select(RegionKey[Work]()).try_clone(),
        cleanup.select(RegionKey[Cleanup]()).try_clone(),
    )
    var diagnostics = PreparedCleanupConfig[Int].new(
        PreparedCleanupPool[Int].prepare(plan, 16, 8),
        cleanup.select(RegionKey[Cleanup]()).try_clone(),
    )
    var scopes = (
        PreparedScopePool[Int]
        .prepare(plan, 8, PreparedScopeLimits(8, 0), memory)
        .with_cleanup(diagnostics^)
    )
    var execution = PreparedScopedExecution[Int].try_new(scopes, frames)
    var backing = plan^.seal()
    var count = 5
    var inputs = prepare_inputs(application, count)
    var width = PositiveWidth(2)
    var traversal = for_each_concurrent_shared[
        Int, Int, Int, Application, Int, transform, project
    ](storage, execution, width, inputs.try_clone(), 10)
    print("cold traversal constructed for inputs:", count)
    # Native completion order may vary; publication retains the input order.
    for pass_number in range(2):
        var result = traversal.run(application, Errors())
        try:
            var ordered = result^.take()
            print("traversal pass:", pass_number)
            var index = 0
            for value in ordered.as_span():
                print("input index and result:", index, value)
                index += 1
            _ = ordered^
        except error:
            raise Error(
                String(t"concurrent traversal failed with code {error}")
            )
    _ = traversal^
    _ = inputs^
    application.task_provider().close()
    _ = application^
    _ = execution^
    _ = scopes^
    _ = frames^
    _ = storage^
    _ = memory^
    _ = recipes^
    _ = work^
    _ = cleanup^
    _ = backing^
