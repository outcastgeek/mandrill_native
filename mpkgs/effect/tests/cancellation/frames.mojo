from effect.core.computation import Effect, HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Defect,
    Refusal,
    ProviderFailure,
    Finalization,
)
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    SlotLease,
)
from effect.memory.frames import RunFrames
from effect.runtime.poll import RunContext
from effect.runtime.framed import try_owned_run_with_frames
from std.testing import assert_true, assert_false, assert_equal


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var error: Refusal) -> Int:
        return -error.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, error: ProviderFailure) -> Int:
        return -2

    def defect(self, var error: Defect) -> Int:
        return -3

    def finalization(self, var error: Finalization[Int]) -> Int:
        return -4


@fieldwise_init
struct Env(HasMemory):
    var memory_owner: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_owner


def refused(error: MemoryError) -> Int:
    return -error.code


def work(value: Int, mut env: Env) -> Outcome[Int, Int]:
    _ = env
    return Outcome[Int, Int].success(value)


def main() raises:
    var plan = MemoryPlan(65536)
    var work_memory = PreparedMemory(24, 2048)
    var cleanup = PreparedMemory(8, 2048)
    var frames = (
        RunFrames(work_memory.try_clone(), cleanup.try_clone())
        .with_cancellation(plan, 2, 1)
        .with_child_cancellation_groups(plan, 2, 1, 2, 2)
    )
    var root = RunContext()
    frames._configure_context(root)
    var child = root._fork(work_memory)
    root.mask_depth = 1
    var protected = root._fork(work_memory)
    root.mask_depth = 0
    assert_equal(frames.usage().cancellations.value().active, 2)
    assert_equal(frames.usage().child_cancellations.value().active, 1)
    var held = Array[Optional[SlotLease[Int]], 24]()
    for index in range(24):
        try:
            held[index] = work_memory.reserve[Int]().initialize(index)
        except error:
            assert_equal(error.code, MemoryError.NoSlot)
            break
    var before = work_memory.usage().attempts
    root.request_cancel()
    assert_true(child.interrupted())
    assert_false(protected.interrupted())
    assert_equal(work_memory.usage().attempts, before)
    protected.request_cancel()
    assert_true(protected.interrupted())
    _ = child^
    _ = protected^
    _ = root^
    _ = held^
    assert_equal(frames.usage().cancellations.value().active, 0)
    assert_equal(frames.usage().child_cancellations.value().active, 0)
    assert_equal(work_memory.usage().active, 0)

    var child_only = RunFrames(
        work_memory.try_clone(), cleanup.try_clone()
    ).with_child_cancellation(plan, 1, 0)
    var ordinary_root = RunContext()
    child_only._configure_context(ordinary_root)
    var selected_child = ordinary_root._fork(work_memory)
    assert_false(Bool(child_only.usage().cancellations))
    assert_equal(child_only.usage().child_cancellations.value().active, 1)
    ordinary_root.request_cancel()
    assert_true(selected_child.interrupted())
    _ = ordinary_root^
    _ = selected_child^
    assert_equal(child_only.usage().child_cancellations.value().active, 0)
    assert_equal(work_memory.usage().active, 0)

    # Framed run storage and R's application authority are independently selected.
    var application = PreparedMemory(0, 64)
    var construction = PreparedMemory(8, 2048)
    var recipe = Effect[Int, Int, Env].leaf[Int, work, refused](
        42, construction
    )
    var driver, observer = try_owned_run_with_frames(
        frames, Errors(), recipe^, Env(application.try_clone()), wake=True
    )
    var escaped = driver.cancellation_handle()
    assert_equal(frames.usage().cancellations.value().active, 1)
    assert_true(escaped.request())
    assert_true(driver.poll())
    var exit = observer.poll()
    var interrupted = False
    try:
        _ = exit.take().take()
    except error:
        assert_equal(error, -1)
        interrupted = True
    assert_true(interrupted)
    _ = driver^
    _ = observer^
    assert_equal(frames.usage().cancellations.value().active, 1)
    _ = escaped^
    assert_equal(frames.usage().cancellations.value().active, 0)
    assert_equal(application.usage().attempts, 0)
    assert_equal(work_memory.usage().active, 0)
    assert_equal(cleanup.usage().active, 0)
    print(
        "Framed cancellation: selected root/child banks, protected independent"
        " root, work exhaustion, prestart cancellation and escaped host custody"
        " passed"
    )
