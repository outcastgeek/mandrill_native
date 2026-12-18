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
struct State(Movable, UnsafeAuditedCapture):
    var marker: Int
    var entered: Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin]
    var released: Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin]
    var hold: Bool

    @staticmethod
    def audit_capture():
        # Explicit destructor-test controls entered/released remain alive
        # until both MAX callbacks synchronize and final assertions complete.
        comptime fields = reflect[Self].field_types()
        comptime assert (
            reflect[Self].field_count() == 4
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[0] == Int
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[1] == Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin]
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[2] == Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin]
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[3] == Bool
        ), "fixture ownership shape changed; review audit"
        require_owned_capture[Int]()
        require_owned_capture[Bool]()

    def __deinit__(deinit self):
        if self.hold:
            self.entered[].store(1)
            var waiter = SpinWaiter()
            while self.released[].load() == 0:
                waiter.wait()


def inspect(value: State) -> Int:
    return value.marker


@fieldwise_init
struct Job(ParallelJob, UnsafeAuditedCapture):
    var reference: AtomicRef[State]
    var entered: Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin]
    var released: Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin]
    var role: Int
    var observed: Int

    @staticmethod
    def audit_capture():
        # The reference owns checked State. The exact fixture atomics remain
        # alive across both workers, old-state destruction and synchronization.
        comptime fields = reflect[Self].field_types()
        comptime assert (
            reflect[Self].field_count() == 5
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[0] == AtomicRef[State]
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[1] == Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin]
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[2] == Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin]
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[3] == Int and fields[4] == Int
        ), "fixture ownership shape changed; review audit"
        require_owned_capture[State]()

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        if self.role == 0:
            var entered = self.entered
            var released = self.released

            def replacement() {entered, released} -> State:
                return State(2, entered, released, False)

            self.reference.set_with_now(replacement)
        else:
            var waiter = SpinWaiter()
            while self.entered[].load() == 0:
                if cancellation.is_requested():
                    self.released[].store(1)
                    return .interrupted
                waiter.wait()
            self.observed = self.reference.with_now(inspect)
            self.released[].store(1)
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
    return Outcome[Int, Int].success(jobs.value()[1].observed)


def main() raises:
    var entered = Atomic[Int64](0)
    var released = Atomic[Int64](0)
    # Fixture atomics stay live through both joined native jobs.
    var ep = Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=entered))
    )
    var rp = Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=released))
    )
    var memory = PreparedMemory(1, 512)
    var admitted = AtomicRef[State].prepare(memory, State(1, ep, rp, True))
    var reference: AtomicRef[State]
    try:
        reference = admitted^.take()
    except error:
        raise Error("unexpected refusal")
    var jobs: Array[Job, 2] = [
        Job(reference.try_clone(), ep, rp, 0, -1),
        Job(reference.try_clone(), ep, rp, 1, -1),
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
    assert_equal(result^.take(), 2)
    assert_equal(entered.load(), 1)
    assert_equal(released.load(), 1)
    assert_equal(reference.with_now(inspect), 2)
    print(
        "Reference: another worker reads replacement while old destructor is"
        " held"
    )
