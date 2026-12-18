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
    LibraryDefect,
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
    var retired: Atomic[Int64]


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

    def __deinit__(deinit self):
        _ = self.gate._unsafe_mut_pointer()[].retired.fetch_add(1)
        _ = self.gate^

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


def exercise(memory: PreparedMemory) raises:
    var construction = PreparedMemory(8, 2048)
    var reserved = memory.reserve[Gate]()
    var gate = (
        reserved
        ^.initialize(
            Gate(
                Atomic(Int64(0)),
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
    var admitted = start_effect(Policy(), recipe^, env^)
    var (driver, observer) = admitted^.take()
    if parallelism_level() < 4:
        if parallelism_level() <= 2:
            assert_true(driver.poll())
            assert_equal(gate._unsafe_mut_pointer()[].factories.load(), 0)
            print(
                "MAX undersized actual runtime refuses before accepted owner"
                " exists: PASS"
            )
        else:
            assert_equal(gate._unsafe_mut_pointer()[].factories.load(), 0)
            print(
                "MAX owner-loss fixture needs three independent workers; no"
                " callback started"
            )
        return
    var initially_pending = not driver.poll()
    var signals = gate._unsafe_mut_pointer()
    var deadline = monotonic() + 5_000_000_000
    while signals[].entered.load() != 2 and monotonic() < deadline:
        sleep(0.000001)
    var both_entered = signals[].entered.load() == 2
    if not both_entered:
        driver.request_cancel()
        signals[].release.store(1)
        while not driver.poll():
            sleep(0.000001)
        assert_true(both_entered)
    comptime Driver = type_of(driver)
    var drop_record = memory.reserve[Optional[Driver]]()
    var held_driver = drop_record^.initialize(Optional[Driver](driver^))
    var pointer = Pointer[Optional[Driver], MutUnsafeUntrackedOrigin](
        unsafe_from_address=held_driver.address()
    )
    var controller = DeviceContext.CPU(api="cpu")

    def drop() {var pointer}:
        pointer[] = None

    try:
        controller.enqueue_cpu_function(drop)
    except error:
        signals[].release.store(1)
        pointer[] = None
        raise error^
    deadline = monotonic() + 5_000_000_000
    while signals[].releasing.load() != 2 and monotonic() < deadline:
        sleep(0.000001)
    var both_releasing = signals[].releasing.load() == 2
    var observation_pending = not observer.is_ready()
    # Accepted job storage must survive while both callbacks still use it.
    var retired_before_release = signals[].retired.load()
    signals[].release.store(1)
    controller.synchronize()
    assert_true(initially_pending)
    assert_true(both_releasing)
    assert_true(observation_pending)
    assert_equal(retired_before_release, 0)
    assert_true(observer.is_ready())
    assert_equal(signals[].retired.load(), 2)
    assert_equal(observer.publication_count(), 1)
    var result = observer.poll()
    if case .some(var value) = result^:
        assert_true(value.is_failure())
        try:
            _ = value^.take()
        except error:
            assert_equal(error, 200 + LibraryDefect.RunDriverDropped.code())
    else:
        raise Error("missing driver-loss outcome")
    _ = held_driver


def main() raises:
    var memory = PreparedMemory(20, 4096)
    exercise(memory)
    assert_equal(memory.usage().active, 0)
    if parallelism_level() >= 4:
        print(
            "MAX owner loss joins accepted callbacks before defect publication;"
            " admitted records retire: PASS"
        )
