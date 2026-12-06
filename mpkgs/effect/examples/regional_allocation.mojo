"""Effect output retains its selected region beyond the local environment."""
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
from effect import (
    RegionAllocator,
    RegionAllocation,
    RegionAllocationDemand,
    MemoryLayout,
)


struct Payloads:
    pass


struct Recipes:
    pass


struct Cleanup:
    pass


@fieldwise_init
struct Application(HasMemory):
    var selected: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.selected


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


def allocate_output(
    unused: NoneType, mut application: Application
) -> Outcome[RegionAllocation, Int]:
    try:
        var allocator = RegionAllocator(application.memory())
        var output = allocator.allocate_bytes(16, 8)
        output.fill(UInt8(7))
        output.set(0, UInt8(42))
        return .success(output^.retain())
    except error:
        return .failure(error.code)


def output_from_local_environment(
    selected: PreparedMemory,
    construction: EffectConstruction[Int, Application],
    frames: RunFrames,
) raises -> RegionAllocation:
    var application = Application(selected.try_clone())
    var recipe = Effect[RegionAllocation, Int, Application]._leaf_with_storage[
        NoneType, allocate_output
    ](construction, None)
    var result = recipe.run_with_frames(application, frames, Errors())
    try:
        return result^.take()
    except error:
        raise Error(String(t"output allocation failed with code {error}"))


def main() raises:
    var plan = MemoryPlan(2 * 1024 * 1024)
    var demand = RegionAllocationDemand.for_layout(MemoryLayout(64, 8), 256, 64)
    var payloads = plan.partition(
        Partition[Payloads](2 * demand.cells(), 256, alignment=64)
    )
    var recipes = plan.partition(Partition[Recipes](64, 4096))
    var cleanup = plan.partition(Partition[Cleanup](32, 4096))
    var selected = payloads.select(RegionKey[Payloads]()).try_clone()
    var construction = EffectConstruction[Int, Application](
        recipes.select(RegionKey[Recipes]()).try_clone(), capacity
    )
    var frames = RunFrames(
        recipes.select(RegionKey[Recipes]()).try_clone(),
        cleanup.select(RegionKey[Cleanup]()).try_clone(),
    )
    var backing = plan^.seal()
    print(
        "cells and charged bytes per maximum output:",
        demand.cells(),
        demand.charged_bytes(),
    )
    var output = output_from_local_environment(selected, construction, frames)
    print("output after local environment return:", len(output), output.get(0))
    var allocator = RegionAllocator(selected)
    var alias = allocator.try_clone()
    print(
        "cloned allocator retains exact selected owner:",
        allocator.same_owner(alias),
    )
    var held = alias.allocate_bytes(16, 8)
    try:
        var unavailable = allocator.allocate_bytes(16, 8)
        _ = unavailable^
    except error:
        print("selected region capacity refusal:", error.code)
    _ = held^
    var recovered = allocator.allocate_bytes(16, 8)
    print("allocation after release:", len(recovered))
    _ = recovered^
    # Resize admits replacement storage before transferring ownership, retaining
    # the initialized prefix and the original selected allocation authority.
    output.resize(64, 8)
    print("resized length and retained first byte:", len(output), output.get(0))
    _ = output^
    print("selected payload cells still active:", selected.usage().active)
    _ = alias^
    _ = allocator^
    _ = selected^
    _ = construction^
    _ = frames^
    _ = payloads^
    _ = recipes^
    _ = cleanup^
    _ = backing^
