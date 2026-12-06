from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from std.reflection import reflect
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
    Reservation,
)
from effect.core.computation import HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    CleanupRecord,
    ReadyCleanup,
    CleanupFailure,
    CleanupCustody,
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
    race_pending_effect,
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
struct Job(ParallelJob, UnsafeAuditedCapture):
    var gate: SharedSlot[Gate]
    var fast: Bool
    var output: Optional[Outcome[Int, Int]]
    var reserved: Optional[Reservation[CleanupRecord[Int]]]
    var cleanup: Optional[ReadyCleanup[Int]]

    @staticmethod
    def audit_capture():
        # Concrete fixture owns its Gate slot; its opaque Optional/Outcome
        # contains only owned Int arms. No borrowed application payload is hidden.
        comptime fields = reflect[Self].field_types()
        comptime assert (
            reflect[Self].field_count() == 5
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[0] == SharedSlot[Gate]
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[1] == Bool
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[2] == Optional[Outcome[Int, Int]]
        ), "fixture ownership shape changed; review audit"
        require_owned_capture[SharedSlot[Gate]]()
        require_owned_capture[Int]()
        comptime assert fields[3] == Optional[Reservation[CleanupRecord[Int]]]
        comptime assert fields[4] == Optional[ReadyCleanup[Int]]

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        var gate = self.gate._unsafe_mut_pointer()
        if self.fast:
            while gate[].entered.load() == 0:
                sleep(0.000001)
            self.output = Outcome[Int, Int].failure(55)
            return .job_failed
        _ = gate[].entered.fetch_add(1)
        while not cancellation.is_requested():
            sleep(0.000001)
        _ = gate[].releasing.fetch_add(1)
        while gate[].release.load() == 0:
            sleep(0.000001)
        self.output = Outcome[Int, Int].failure(777)
        self.cleanup = ReadyCleanup(
            self.reserved.take(), CleanupFailure[Int].failure(66)
        )
        return .job_failed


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
        var primary = reason.primary.visit[Int](
            success_code,
            error_code,
            defect_code,
            interrupted_code,
            refusal_code,
            provider_code,
        )
        if primary != 55 or reason.cleanups.count() != 1:
            return 9998
        var next = reason.cleanups.pop()
        var cleanup = next.take()
        return primary * 100 + cleanup.visit[Int](
            error_code,
            defect_code,
            interrupted_code,
            refusal_code,
            provider_code,
        )


def success_code() -> Int:
    return 0


def error_code(error: Int) -> Int:
    return error


def defect_code(error: Defect) -> Int:
    return -1


def interrupted_code() -> Int:
    return -2


def refusal_code(error: Refusal) -> Int:
    return -3


def provider_code(error: ProviderFailure) -> Int:
    return -4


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
            Job(
                env.gate.try_clone(),
                False,
                None,
                env.memory().reserve[CleanupRecord[Int]](),
                None,
            ),
            Job(env.gate.try_clone(), True, None, None, None),
        ]
        return Outcome[SlotLease[Array[Job, 2]], Int].success(
            reserved^.initialize(jobs^)
        )
    except error:
        return Outcome[SlotLease[Array[Job, 2]], Int].failure(on_memory(error))


def finish(
    var jobs: SlotLease[Array[Job, 2]], report: ParallelReport
) -> Outcome[Int, Int]:
    if (
        report.winner != 1
        or report.status != TaskStatus.job_failed
        or report.cleanup_failures != 1
    ):
        return Outcome[Int, Int].failure(9999)
    var primary = 0
    try:
        var winner = jobs.value()[1].output.take()
        _ = winner^.take()
    except error:
        primary = error
    return Outcome[Int, Int].failure(primary)


def collect_cleanup(
    mut jobs: SlotLease[Array[Job, 2]], report: ParallelReport
) -> CleanupCustody[Int]:
    var custody = CleanupCustody[Int]()
    for i in range(2):
        if i != report.winner and jobs.value()[i].cleanup:
            custody.append(jobs.value()[i].cleanup.take())
    return custody^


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
    var recipe = race_pending_effect[
        Int,
        Job,
        Int,
        Policy,
        Env,
        2,
        prepare,
        finish,
        collect_cleanup,
        on_memory,
    ](7, Policy(), construction)
    var admitted = start_effect(Policy(), recipe^, env^)
    var (driver, observer) = admitted^.take()
    if parallelism_level() <= 2:
        assert_true(driver.poll())
        print("MAX race refuses undersized runtime before callbacks: PASS")
        return
    var initially_pending = not driver.poll()
    var signals = gate._unsafe_mut_pointer()
    var deadline = monotonic() + 5_000_000_000
    while signals[].releasing.load() == 0 and monotonic() < deadline:
        sleep(0.000001)
    var cleanup_entered = signals[].releasing.load() == 1
    var publication_pending = not observer.is_ready()
    var cleanup_pending = not driver.poll()
    # Always release cleanup before any assertion that could unwind the driver.
    signals[].release.store(1)
    if not cleanup_entered:
        driver.request_cancel()
    while not driver.poll():
        sleep(0.000001)
    assert_true(initially_pending)
    assert_true(cleanup_entered)
    assert_true(publication_pending)
    assert_true(cleanup_pending)
    assert_equal(observer.publication_count(), 1)
    var result = observer.poll()
    if case .some(var value) = result^:
        assert_true(value.is_failure())
        try:
            _ = value^.take()
        except error:
            assert_equal(error, 5566)
    else:
        raise Error("missing settled race outcome")


def main() raises:
    var memory = PreparedMemory(20, 4096)
    exercise(memory)
    assert_equal(memory.usage().active, 0)
    if parallelism_level() > 2:
        print(
            "MAX failed race winner waits for held loser cleanup and retains"
            " both typed failures: PASS"
        )
