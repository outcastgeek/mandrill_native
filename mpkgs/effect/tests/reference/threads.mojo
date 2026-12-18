from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from std.reflection import reflect
from effect.runtime.max_cpu import empty_cleanup
from std.atomic import Atomic
from std.collections import Array
from std.utils.lock import SpinWaiter
from effect.concurrent.reference import AtomicRef
from effect.memory.storage import PreparedMemory
from effect.runtime.parallel import (
    ParallelJob,
    CancellationView,
    TaskStatus,
    ParallelReport,
)
from effect.runtime.max_cpu import MAXCPUProvider, MAXParallelOperation
from effect.runtime.poll import RunContext
from effect.memory.storage import SlotLease
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from max.gpu.host import DeviceContext
from std.time import sleep
from std.testing import assert_equal


@fieldwise_init
struct State(Movable):
    var number: Int


def increment(value: State) -> Tuple[Int, State]:
    return (value.number, State(value.number + 1))


def inspect(value: State) -> Int:
    return value.number


@fieldwise_init
struct Job(ParallelJob, UnsafeAuditedCapture):
    var reference: AtomicRef[State]
    var entered: Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin]

    @staticmethod
    def audit_capture():
        # The AtomicRef owns a checked State cell. The raw fixture barrier
        # points to entered, which remains live until MAX joins and assertions.
        comptime fields = reflect[Self].field_types()
        comptime assert (
            reflect[Self].field_count() == 2
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[0] == AtomicRef[State]
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[1] == Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin]
        ), "fixture ownership shape changed; review audit"
        require_owned_capture[State]()

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        _ = self.entered[].fetch_add(1)
        var waiter = SpinWaiter()
        while self.entered[].load() < 2:
            if cancellation.is_requested():
                return .interrupted
            waiter.wait()
        for _ in range(10000):
            _ = self.reference.modify_now(increment)
        return .success


struct Policy(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var value: Refusal) -> Int:
        return -100 - value.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, value: ProviderFailure) -> Int:
        return -200 - value.code

    def defect(self, var value: Defect) -> Int:
        return -300 - value.code

    def finalization(self, var value: Finalization[Int]) -> Int:
        return -400


def finish(
    var jobs: SlotLease[Array[Job, 2]], report: ParallelReport
) -> Outcome[Int, Int]:
    if report.status.code != 0:
        return Outcome[Int, Int].failure(report.status.code)
    return Outcome[Int, Int].success(0)


def main() raises:
    var memory = PreparedMemory(1, 512)
    var admitted = AtomicRef[State].prepare(memory, State(0))
    var reference: AtomicRef[State]
    try:
        reference = admitted^.take()
    except error:
        raise Error("unexpected refusal")
    var entered = Atomic[Int64](0)
    # The fixture-owned barrier stays live through both joined jobs.
    var gate = Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=entered))
    )
    var jobs: Array[Job, 2] = [
        Job(reference.try_clone(), gate),
        Job(reference.try_clone(), gate),
    ]
    var working = PreparedMemory(8, 1024)
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var provider = MAXCPUProvider[2](contexts^, working)
    var prepared = working.reserve[Array[Job, 2]]().initialize(jobs^)
    var operation = MAXParallelOperation[
        Job, Int, Policy, 2, 2, finish, empty_cleanup[Job, Int, 2]
    ](Policy())
    operation.start(provider, prepared^, working)
    var context = RunContext()
    var terminal = operation.poll(context)
    while not terminal:
        sleep(0.000001)
        terminal = operation.poll(context)
    var result = operation.classify(terminal.take())
    assert_equal(result^.take(), 0)
    assert_equal(entered.load(), 2)
    assert_equal(reference.with_now(inspect), 20000)
    print(
        "Reference: two real workers, 20000 compound updates, no lost"
        " transition"
    )
