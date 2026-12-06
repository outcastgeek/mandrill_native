from effect.runtime.max_cpu import empty_cleanup
from std.time import sleep, monotonic
from std.runtime import parallelism_level
from std.atomic import Atomic
from std.testing import assert_equal, assert_false, assert_true
from effect.memory.storage import (
    PreparedMemory,
    SlotLease,
    SharedSlot,
    MemoryError,
)
from effect.core.computation import HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.runtime.async_run import start_effect
from effect.runtime.parallel import (
    ParallelJob,
    CancellationView,
    TaskStatus,
    ParallelReport,
)
from effect.runtime.max_cpu import (
    MAXCPUProvider,
    HasMAXCPUProvider,
    parallel_pending_effect,
)
from max.gpu.host import DeviceContext


@fieldwise_init
struct Gate(Movable):
    var factories: Atomic[Int64]
    var entered: Atomic[Int64]
    var releasing: Atomic[Int64]
    var release: Atomic[Int64]


@fieldwise_init
struct Env(HasMAXCPUProvider, HasMemory):
    var storage: PreparedMemory
    comptime cpu_width = 2
    var tasks: MAXCPUProvider[2]
    var gate: SharedSlot[Gate]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def cpu_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.tasks


@fieldwise_init
struct Job(ParallelJob):
    var gate: SharedSlot[Gate]

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        var gate = self.gate._unsafe_mut_pointer()
        _ = gate[].entered.fetch_add(1)
        while not cancellation.is_requested():
            sleep(0.000001)
        _ = gate[].releasing.fetch_add(1)
        while gate[].release.load() == 0:
            sleep(0.000001)
        return .interrupted


struct Policy(Copyable, FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return 90

    def interruption(self) -> Int:
        return 91

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return 100 + reason.code

    def defect(self, var reason: Defect) -> Int:
        return 200 + reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return 300


def on_memory(error: MemoryError) -> Int:
    return 90


def on_cancel() -> Int:
    return 91


def on_loss() -> Int:
    return 92


def prepare(input: Int, mut env: Env) -> Outcome[SlotLease[Array[Job, 2]], Int]:
    _ = env.gate._unsafe_mut_pointer()[].factories.fetch_add(1)
    try:
        var reserved = env.memory().reserve[Array[Job, 2]]()
        var jobs: Array[Job, 2] = [
            Job(env.gate.try_clone()),
            Job(env.gate.try_clone()),
        ]
        return Outcome[SlotLease[Array[Job, 2]], Int].success(
            reserved^.initialize(jobs^)
        )
    except error:
        return Outcome[SlotLease[Array[Job, 2]], Int].failure(on_memory(error))


def finish(
    var jobs: SlotLease[Array[Job, 2]], status: ParallelReport
) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(42)


@fieldwise_init
struct SmallJob(Copyable, ParallelJob):
    var result: Int

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        self.result = 42
        return .success


def prepare_small[
    count: Int
](input: NoneType, mut env: Env) -> Outcome[
    SlotLease[Array[SmallJob, count]], Int
]:
    comptime Result = Outcome[SlotLease[Array[SmallJob, count]], Int]
    try:
        var jobs = Array[SmallJob, count](fill=SmallJob(0))
        return Result.success(
            env.memory().reserve[Array[SmallJob, count]]().initialize(jobs^)
        )
    except error:
        return Result.failure(on_memory(error))


def finish_small[
    count: Int
](
    var jobs: SlotLease[Array[SmallJob, count]],
    report: ParallelReport,
) -> Outcome[Int, Int]:
    if report.accepted != count:
        return Outcome[Int, Int].failure(999)
    var total = 0
    for index in range(count):
        total += jobs.value()[index].result
    return Outcome[Int, Int].success(total)


def exercise_small_batch[count: Int](memory: PreparedMemory) raises:
    var construction = PreparedMemory(2, 2048)
    var gate = (
        memory.reserve[Gate]()
        .initialize(
            Gate(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
            )
        )
        .share()
    )
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var env = Env(
        memory.try_clone(), MAXCPUProvider[2](contexts^, memory), gate^
    )
    comptime if count == 0:
        env.tasks.close()
    var recipe = parallel_pending_effect[
        NoneType,
        SmallJob,
        Int,
        Policy,
        Env,
        count,
        prepare_small[count],
        finish_small[count],
        empty_cleanup[SmallJob, Int, count],
        on_memory,
    ](None, Policy(), construction)
    assert_equal(recipe.run(env, Policy()).take(), 42 * count)
    assert_equal(env.tasks.submitted(), count)


def exercise(memory: PreparedMemory) raises:
    var construction = PreparedMemory(8, 2048)
    var gate_slot = memory.reserve[Gate]()
    var gate = (
        gate_slot
        ^.initialize(
            Gate(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
            )
        ).share()
    )
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var env = Env(
        memory.try_clone(),
        MAXCPUProvider[2](contexts^, memory),
        gate.try_clone(),
    )
    var recipe = parallel_pending_effect[
        Int,
        Job,
        Int,
        Policy,
        Env,
        2,
        prepare,
        finish,
        empty_cleanup[Job, Int, 2],
        on_memory,
    ](7, Policy(), construction)
    assert_equal(gate._unsafe_mut_pointer()[].factories.load(), 0)
    var admitted = start_effect(Policy(), recipe^, env^, wake=True)
    var (driver, observer) = admitted^.take()
    assert_equal(gate._unsafe_mut_pointer()[].factories.load(), 0)
    if parallelism_level() <= 2:
        assert_true(driver.poll())
        assert_equal(gate._unsafe_mut_pointer()[].factories.load(), 0)
        var rejected = observer.poll()
        if case .some(var outcome) = rejected^:
            assert_true(outcome.is_failure())
            try:
                _ = outcome^.take()
            except error:
                assert_equal(error, 101)
        else:
            raise Error("missing capacity refusal")
        print(
            "MAX undersized actual runtime refuses before factory/submission:"
            " PASS"
        )
        return
    var first_pending = not driver.poll()
    var shared = gate._unsafe_mut_pointer()
    var deadline = monotonic() + 5_000_000_000
    while shared[].entered.load() != 2 and monotonic() < deadline:
        sleep(0.000001)
    var both_entered = shared[].entered.load() == 2
    if not both_entered:
        driver.request_cancel()
        shared[].release.store(1)
        while not driver.poll():
            sleep(0.000001)
        assert_true(both_entered)
    var cancellation = driver.cancellation_handle()
    assert_true(cancellation.request())
    # The external handle must reach workers before the driver polls again.
    deadline = monotonic() + 5_000_000_000
    while shared[].releasing.load() != 2 and monotonic() < deadline:
        sleep(0.000001)
    var both_releasing = shared[].releasing.load() == 2
    if not both_releasing:
        shared[].release.store(1)
        while not driver.poll():
            sleep(0.000001)
        assert_true(both_releasing)
    var cancellation_pending = not driver.poll()
    var observation_pending = not observer.is_ready()
    var cleanup_pending = not driver.poll()
    shared[].release.store(1)
    while not driver.poll():
        sleep(0.000001)
    assert_true(first_pending)
    assert_true(cancellation_pending)
    assert_true(observation_pending)
    assert_true(cleanup_pending)
    assert_equal(observer.publication_count(), 1)
    var result = observer.poll()
    if case .some(var value) = result^:
        assert_true(value.is_failure())
        try:
            _ = value^.take()
        except error:
            assert_equal(error, 91)
    else:
        raise Error("missing cancellation outcome")


def main() raises:
    var memory = PreparedMemory(16, 4096)
    exercise(memory)
    assert_equal(memory.usage().active, 0)
    exercise_small_batch[0](memory)
    assert_equal(memory.usage().active, 0)
    if parallelism_level() > 1:
        exercise_small_batch[1](memory)
        assert_equal(memory.usage().active, 0)
    if parallelism_level() > 2:
        print(
            "MAX Effect.pending launches independently; caller stays pending; R"
            " cancellation propagates; publication waits for cleanup: PASS"
        )
