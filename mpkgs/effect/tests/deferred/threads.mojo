from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from std.reflection import reflect
from effect.runtime.max_cpu import empty_cleanup
from std.atomic import Atomic
from std.collections import Array
from effect.concurrent.deferred import Deferred
from effect.memory.storage import PreparedMemory
from effect.core.outcome import Outcome, FailureReason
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
struct Producer(ParallelJob, UnsafeAuditedCapture):
    var deferred: Deferred[Int, Int]
    var entered: Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin]
    var number: Int
    var rejected: Bool

    @staticmethod
    def audit_capture():
        # Deferred owns its checked Int/Int state. The explicit fixture
        # barrier remains alive through MAX synchronization and final reads.
        comptime fields = reflect[Self].field_types()
        comptime assert (
            reflect[Self].field_count() == 4
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[0] == Deferred[Int, Int]
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[1] == Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin]
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[2] == Int and fields[3] == Bool
        ), "fixture ownership shape changed; review audit"
        require_owned_capture[Int]()
        require_owned_capture[Bool]()

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        _ = self.entered[].fetch_add(1)
        while self.entered[].load() < 2:
            if cancellation.is_requested():
                return .interrupted
        var rejected = self.deferred.publish_expected_outcome(
            Outcome[Int, Int].success(self.number)
        )
        self.rejected = Bool(rejected)
        return .success


def inspect(value: Int) -> Int:
    return value


def unexpected(reason: FailureReason[Int]) -> Int:
    return -1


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
    var jobs: SlotLease[Array[Producer, 2]], report: ParallelReport
) -> Outcome[Int, Int]:
    if report.status.code != 0:
        return Outcome[Int, Int].failure(report.status.code)
    if Int(jobs.value()[0].rejected) + Int(jobs.value()[1].rejected) != 1:
        return Outcome[Int, Int].failure(-1)
    return Outcome[Int, Int].success(17 if jobs.value()[0].rejected else 29)


def main() raises:
    var memory = PreparedMemory(4, 512)
    var deferred = Deferred[Int, Int].prepare(memory)
    var entered = Atomic[Int64](0)
    # Fixture atomic remains live until the MAX operation joins both workers.
    var gate = Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=entered))
    )
    var jobs: Array[Producer, 2] = [
        Producer(deferred.try_clone(), gate, 17, False),
        Producer(deferred.try_clone(), gate, 29, False),
    ]
    var working = PreparedMemory(8, 1024)
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var provider = MAXCPUProvider[2](contexts^, working)
    var prepared = working.reserve[Array[Producer, 2]]().initialize(jobs^)
    var operation = MAXParallelOperation[
        Producer, Int, Policy, 2, 2, finish, empty_cleanup[Producer, Int, 2]
    ](Policy())
    operation.start(provider, prepared^, working)
    var context = RunContext()
    var terminal = operation.poll(context)
    while not terminal:
        sleep(0.000001)
        terminal = operation.poll(context)
    var result = operation.classify(terminal.take())
    var loser = result^.take()
    assert_equal(entered.load(), 2)
    var shared = deferred.try_share()
    var observed = shared.take()
    assert_equal(observed.visit(inspect, unexpected), 29 if loser == 17 else 17)
    print(
        "Deferred: two real producers reach barrier; exactly one first writer"
    )
