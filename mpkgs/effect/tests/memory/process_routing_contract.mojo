"""Actual Effect storage shares an explicit process root without installing hooks."""
from std.testing import assert_equal, assert_true
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.program import ProgramAllocator
from effect.memory.storage import (
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    MemoryError,
    SlotLease,
)


struct Work:
    pass


struct Recipes:
    pass


struct Empty:
    pass


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory
    var calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def allocate(
    unit: NoneType, mut env: Environment
) -> Outcome[SlotLease[Int], MemoryError]:
    env.calls += 1
    try:
        return Outcome[SlotLease[Int], MemoryError].success(
            env.frames.reserve[Int]().initialize(73)
        )
    except error:
        return Outcome[SlotLease[Int], MemoryError].failure(error^)


def on_memory(error: MemoryError) -> MemoryError:
    return error.copy()


struct Policy(FailurePolicy):
    comptime E = MemoryError

    def __init__(out self):
        pass

    def refusal(self, var error: Refusal) -> MemoryError:
        return MemoryError(
            error.code, error.requested_bytes, error.available_bytes
        )

    def interruption(self) -> MemoryError:
        return MemoryError(MemoryError.Closed)

    def provider_failure(self, error: ProviderFailure) -> MemoryError:
        return MemoryError(MemoryError.UnsupportedRunContract)

    def defect(self, var error: Defect) -> MemoryError:
        return MemoryError(MemoryError.UnsupportedRunContract)

    def finalization(self, var error: Finalization[MemoryError]) -> MemoryError:
        return MemoryError(MemoryError.UnsupportedRunContract)


def routed_effect() raises -> Tuple[SlotLease[Int], PreparedMemory]:
    var allocator = ProgramAllocator.with_process_root(
        128 * 1024, slot_bytes=4096, alignment=4096
    )
    var active = allocator.active_region()
    guard case .some(var process) = active^ else:
        raise Error("configured process root was not available")
    var plan = MemoryPlan(16 * 1024, backing=process)
    var work = plan.partition(Partition[Work](6, 1024))
    var recipes = plan.partition(Partition[Recipes](2, 1024))
    var empty = plan.partition(Partition[Empty](0, 1024))
    assert_equal(plan.report().native_blocks, 0)
    var sealed = plan^.seal()
    var construction = recipes.select(RegionKey[Recipes]()).try_clone()
    var recipe = Effect[SlotLease[Int], MemoryError, Environment].leaf[
        NoneType, allocate, on_memory
    ](None, construction)
    var refused_env = Environment(
        empty.select(RegionKey[Empty]()).try_clone(), 0
    )
    var refused = recipe.run(refused_env, Policy())
    var code = refused.visit(
        lambda (value: SlotLease[Int]) -> Int: 0,
        lambda (error: MemoryError) -> Int: error.code,
    )
    assert_equal(code, MemoryError.NoSlot)
    assert_equal(refused_env.calls, 0)
    var env = Environment(work.select(RegionKey[Work]()).try_clone(), 0)
    var completed = recipe.run(env, Policy())
    assert_equal(env.calls, 1)
    assert_equal(allocator.usage().allocation_calls, 0)
    var receipt: SlotLease[Int]
    try:
        receipt = completed^.take()
    except error:
        raise Error("explicit process-backed Effect allocation failed")
    return receipt^, process^


def main() raises:
    var receipt, process = routed_effect()
    assert_equal(receipt.value(), 73)
    assert_true(process.usage().active > 0)
    _ = receipt^
    assert_equal(process.usage().active, 0)
