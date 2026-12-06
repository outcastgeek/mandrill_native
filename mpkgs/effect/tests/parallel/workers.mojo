from effect.runtime.max_cpu import empty_cleanup
from max.gpu.host import DeviceContext
from std.atomic import Atomic
from std.runtime import parallelism_level
from std.time import sleep, monotonic
from std.testing import assert_equal, assert_true, assert_raises
from effect.memory.storage import PreparedMemory, SlotLease, SharedSlot
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.runtime.poll import RunContext
from effect.runtime.parallel import (
    ParallelJob,
    CancellationView,
    TaskStatus,
    ParallelReport,
    PositiveWidth,
    InvalidWidth,
)
from effect.runtime.max_cpu import MAXCPUProvider, MAXParallelOperation


@fieldwise_init
struct Gate(Movable):
    var entered: Atomic[Int64]
    var active: Atomic[Int64]
    var maximum: Atomic[Int64]


@fieldwise_init
struct Job(ParallelJob):
    var gate: SharedSlot[Gate]
    var barrier: Int
    var value: Int
    var output: Int

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        var gate = self.gate._unsafe_mut_pointer()
        var live = gate[].active.fetch_add(1) + 1
        var observed = gate[].maximum.load()
        while live > observed:
            if gate[].maximum.compare_exchange(observed, live):
                break
        _ = gate[].entered.fetch_add(1)
        var deadline = monotonic() + 5_000_000_000
        while (
            gate[].entered.load() < Int64(self.barrier)
            and monotonic() < deadline
        ):
            sleep(0.000001)
        if (
            gate[].entered.load() < Int64(self.barrier)
            or cancellation.is_requested()
        ):
            _ = gate[].active.fetch_sub(1)
            return .job_failed
        self.output = self.value * 2
        _ = gate[].active.fetch_sub(1)
        return .success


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


def finish(
    var jobs: SlotLease[Array[Job, 7]], report: ParallelReport
) -> Outcome[Int, Int]:
    var total = 0
    for i in range(7):
        if jobs.value()[i].output != i * 2:
            return Outcome[Int, Int].failure(999)
        total += jobs.value()[i].output
    return Outcome[Int, Int].success(total)


def exercise(memory: PreparedMemory, width: PositiveWidth, barrier: Int) raises:
    var reserved = memory.reserve[Gate]()
    var gate = (
        reserved
        ^.initialize(
            Gate(Atomic(Int64(0)), Atomic(Int64(0)), Atomic(Int64(0)))
        ).share()
    )
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var provider = MAXCPUProvider[2](contexts^, memory)
    var storage = memory.reserve[Array[Job, 7]]()
    var jobs: Array[Job, 7] = [
        Job(gate.try_clone(), barrier, 0, -1),
        Job(gate.try_clone(), barrier, 1, -1),
        Job(gate.try_clone(), barrier, 2, -1),
        Job(gate.try_clone(), barrier, 3, -1),
        Job(gate.try_clone(), barrier, 4, -1),
        Job(gate.try_clone(), barrier, 5, -1),
        Job(gate.try_clone(), barrier, 6, -1),
    ]
    var operation = MAXParallelOperation[
        Job, Int, Policy, 7, 2, finish, empty_cleanup[Job, Int, 7]
    ](Policy(), selected_width=width)
    var has_capacity = provider.has_capacity(width.value())
    var before = memory.usage().attempts
    operation.start(provider, storage^.initialize(jobs^), memory)
    if not has_capacity:
        assert_equal(memory.usage().attempts, before)
    var context = RunContext()
    var result = operation.poll(context)
    while not result:
        sleep(0.000001)
        result = operation.poll(context)
    var outcome = operation.classify(result.take())
    if width.value() <= 2 and width.value() < parallelism_level():
        assert_equal(outcome^.take(), 42)
        assert_equal(gate._unsafe_mut_pointer()[].entered.load(), 7)
        assert_equal(gate._unsafe_mut_pointer()[].active.load(), 0)
        assert_equal(
            gate._unsafe_mut_pointer()[].maximum.load(), Int64(width.value())
        )
        assert_equal(provider.submitted(), width.value())
    else:
        assert_true(outcome.is_failure())
        try:
            _ = outcome^.take()
        except error:
            assert_equal(error, 101)
        assert_equal(gate._unsafe_mut_pointer()[].entered.load(), 0)
        assert_equal(provider.submitted(), 0)


def main() raises:
    var memory = PreparedMemory(16, 4096)
    exercise(memory, PositiveWidth(2), 2)
    assert_equal(memory.usage().active, 0)
    exercise(memory, PositiveWidth(1), 0)
    assert_equal(memory.usage().active, 0)
    exercise(memory, PositiveWidth(3), 0)
    assert_equal(memory.usage().active, 0)
    with assert_raises(error=InvalidWidth(0)):
        _ = PositiveWidth(0)
    print(
        "MAX bounded independent workers, ordered seven-job outputs, checked"
        " runtime widths and physical retirement: PASS"
    )
