from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from std.reflection import reflect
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
    LibraryDefect,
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
struct Job(ParallelJob, UnsafeAuditedCapture):
    var gate: SharedSlot[Gate]
    var slot: Optional[Reservation[CleanupRecord[Int]]]
    var failure: Optional[ReadyCleanup[Int]]
    var code: Int

    @staticmethod
    def audit_capture():
        # Concrete fixture retains Gate ownership and consumes exact typed
        # cleanup reservations into owning ReadyCleanup[Int] cells.
        comptime fields = reflect[Self].field_types()
        comptime assert (
            reflect[Self].field_count() == 4
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[0] == SharedSlot[Gate]
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[1] == Optional[Reservation[CleanupRecord[Int]]]
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[2] == Optional[ReadyCleanup[Int]]
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[3] == Int
        ), "fixture ownership shape changed; review audit"
        require_owned_capture[SharedSlot[Gate]]()
        require_owned_capture[Int]()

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
        # This is an actual cleanup error, produced only after its cleanup gate.
        self.failure = ReadyCleanup(
            self.slot.take(), CleanupFailure[Int].failure(self.code)
        )
        return .job_failed


@fieldwise_init
struct Counts(Movable):
    var finalized: Atomic[Int64]
    var defected: Atomic[Int64]
    var invalid: Atomic[Int64]


def success_code() -> Int:
    return 0


def expected_code(error: Int) -> Int:
    return error


def defect_code(error: Defect) -> Int:
    return error.code


def interruption_code() -> Int:
    return -1


def refusal_code(error: Refusal) -> Int:
    return -2


def provider_code(error: ProviderFailure) -> Int:
    return -3


@fieldwise_init
struct Policy(Copyable, FailurePolicy, UnsafeAuditedCapture):
    comptime E = Int
    var counts: Pointer[Counts, MutUnsafeUntrackedOrigin]

    @staticmethod
    def audit_capture():
        # Explicit unsafe fixture instrumentation: admitted counter_owner is
        # kept live through accepted teardown, final policy and final reads.
        comptime fields = reflect[Self].field_types()
        comptime assert (
            reflect[Self].field_count() == 1
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[0] == Pointer[Counts, MutUnsafeUntrackedOrigin]
        ), "fixture ownership shape changed; review audit"
        require_owned_capture[Counts]()

    def refusal(self, var reason: Refusal) -> Int:
        return 90

    def interruption(self) -> Int:
        return 91

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return 100 + reason.code

    def defect(self, var reason: Defect) -> Int:
        _ = self.counts[].defected.fetch_add(1)
        return 200 + reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        _ = self.counts[].finalized.fetch_add(1)
        var primary = reason.primary.visit[Int](
            success_code,
            expected_code,
            defect_code,
            interruption_code,
            refusal_code,
            provider_code,
        )
        if (
            not reason.primary.is_defect()
            or primary != LibraryDefect.RunDriverDropped.code()
            or reason.cleanups.count() != 2
        ):
            self.counts[].invalid.store(1)
        var combined = 0
        while True:
            var next = reason.cleanups.pop()
            guard case .some(var failure) = next^ else:
                break
            combined = combined * 100 + failure.visit[Int](
                expected_code,
                defect_code,
                interruption_code,
                refusal_code,
                provider_code,
            )
        return primary * 1_000_000 + combined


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
        var first_cleanup = env.memory().reserve[CleanupRecord[Int]]()
        var second_cleanup = env.memory().reserve[CleanupRecord[Int]]()
        var jobs: Array[Job, 2] = [
            Job(env.gate.try_clone(), first_cleanup^, None, 66),
            Job(env.gate.try_clone(), second_cleanup^, None, 67),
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


def collect_cleanup(
    mut jobs: SlotLease[Array[Job, 2]], report: ParallelReport
) -> CleanupCustody[Int]:
    var custody = CleanupCustody[Int]()
    for i in range(2):
        if jobs.value()[i].failure:
            custody.append(jobs.value()[i].failure.take())
    return custody^


def exercise(memory: PreparedMemory) raises:
    var construction = PreparedMemory(8, 2048)
    var counter_slot = memory.reserve[Counts]()
    var counter_owner = counter_slot^.initialize(
        Counts(Atomic(Int64(0)), Atomic(Int64(0)), Atomic(Int64(0)))
    )
    # Instrumentation owner remains live through driver teardown and final policy.
    var counters = Pointer[Counts, MutUnsafeUntrackedOrigin](
        unsafe_from_address=counter_owner.address()
    )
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
    var recipe = parallel_pending_effect[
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
    ](7, Policy(counters), construction)
    var admitted = start_effect(Policy(counters), recipe^, env^)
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
    signals[].release.store(1)
    controller.synchronize()
    assert_true(initially_pending)
    assert_true(both_releasing)
    assert_true(observation_pending)
    assert_true(observer.is_ready())
    assert_equal(observer.publication_count(), 1)
    var result = observer.poll()
    if case .some(var value) = result^:
        assert_true(value.is_failure())
        try:
            _ = value^.take()
        except error:
            assert_equal(
                error, LibraryDefect.RunDriverDropped.code() * 1_000_000 + 6_667
            )
    else:
        raise Error("missing driver-loss outcome")
    assert_equal(counters[].finalized.load(), 1)
    assert_equal(counters[].defected.load(), 0)
    assert_equal(counters[].invalid.load(), 0)
    _ = counter_owner
    _ = held_driver


def main() raises:
    var memory = PreparedMemory(28, 4096)
    exercise(memory)
    assert_equal(memory.usage().active, 0)
    if parallelism_level() >= 4:
        print(
            "MAX driver-loss primary and typed cleanups 66/67 reach one final"
            " policy; admitted records retire: PASS"
        )
