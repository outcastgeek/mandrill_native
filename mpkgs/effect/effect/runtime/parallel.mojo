"""Typed job roles shared by the default MAX CPU provider and stack fallback."""
from std.atomic import Atomic
from std.memory import ImmPointer, MutPointer
from std.runtime._asyncrt import create_raising_task
from std.builtin._coroutine import _suspend_async
from ..core.outcome import FailurePolicy
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from .poll import PendingOperation, _InheritedCancellation
from .async_run import RunDriver
from .wake import _schedule_resume
from .max_settlement import CPUCallbackCompletion


@fieldwise_init
struct InvalidWidth(Equatable, ImplicitlyCopyable, Writable):
    """Allocation-free validation failure retaining the supplied worker width.
    """

    var value: Int

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value


struct PositiveWidth(ImplicitlyCopyable):
    """A checked nonzero runtime worker limit."""

    var _value: Int

    def __init__(out self, value: Int) raises InvalidWidth:
        if value <= 0:
            raise InvalidWidth(value)
        self._value = value

    def value(self) -> Int:
        return self._value


@fieldwise_init
struct TaskStatus(Equatable, ImplicitlyCopyable):
    """Provider boundary status; classify into application E at integration."""

    var code: Int

    comptime success = Self(0)
    comptime rejected = Self(1)
    comptime closed = Self(2)
    comptime interrupted = Self(3)
    comptime worker_lost = Self(4)
    comptime job_failed = Self(5)
    comptime synchronization_failed = Self(6)

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code


@fieldwise_init
struct _JobCancellation(Movable):
    var flag: Atomic[Int64]
    var inherited: Optional[_InheritedCancellation]

    def requested(self) -> Bool:
        return self.flag.load() != 0 or (
            self.inherited and self.inherited.value().requested()
        )


struct CancellationView[origin: ImmOrigin](ImplicitlyCopyable):
    """Borrow the group's cancellation state for one job invocation."""

    var _flag: Optional[ImmPointer[Atomic[Int64], Self.origin]]
    var _group: Optional[ImmPointer[_JobCancellation, Self.origin]]

    def __init__(out self, _flag: ImmPointer[Atomic[Int64], Self.origin]):
        self._flag = _flag
        self._group = None

    def __init__(out self, group: ImmPointer[_JobCancellation, Self.origin]):
        self._flag = None
        self._group = group

    def is_requested(self) -> Bool:
        if case .some(group) = self._group:
            return group[].requested()
        if case .some(flag) = self._flag:
            return flag[].load() != 0
        return False


trait ParallelJob(Deinitable, Movable):
    """An owned job; the provider invokes each mutable job at most once.

    Implementations store their typed output in their own admitted storage and
    return job_failed on expected failure. They must poll cancellation when
    waiting, and complete required cleanup before returning.
    """

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        ...


@fieldwise_init
struct _Batch[J: ParallelJob](Movable):
    # Internal boundary: owners retain jobs/control through callback retirement.
    # next uniquely assigns each job; workers never overlap mutable job access.
    var jobs: MutPointer[Self.J, MutUnsafeUntrackedOrigin]
    var count: Int
    var next: Atomic[Int64]
    var cancellation: _JobCancellation
    var failed: Atomic[Int64]
    var winner: Atomic[Int64]
    var winner_status: Atomic[Int64]
    var finished: Atomic[Int64]
    var race: Bool
    var completion: CPUCallbackCompletion


def _run_job_batch[J: ParallelJob](batch: MutPointer[_Batch[J], _]):
    var cancellation = CancellationView(
        Pointer(to=batch[].cancellation).as_imm()
    )
    while not cancellation.is_requested():
        var index = Int(batch[].next.fetch_add(1))
        if index >= batch[].count:
            break
        # SAFETY: index is nonnegative and below count; owners retain the
        # contiguous typed jobs, and atomic next grants each slot once.
        var result = batch[].jobs.unsafe_offset(index)[].execute(cancellation)
        if batch[].race:
            var expected = Int64(-1)
            if batch[].winner.compare_exchange(expected, Int64(index)):
                batch[].winner_status.store(Int64(result.code))
                batch[].cancellation.flag.store(1)
            elif (
                result != TaskStatus.success
                and result != TaskStatus.interrupted
            ):
                _ = batch[].failed.fetch_add(1)
        elif result != TaskStatus.success:
            _ = batch[].failed.fetch_add(1)
            batch[].cancellation.flag.store(1)
    _ = batch[].finished.fetch_add(1)
    # This signal is the final access to Effect-owned callback state. The
    # completion helper snapshots its native chain before publishing readiness,
    # so the waiter may retire this batch as soon as it observes completion.
    batch[].completion.complete_callback()


@fieldwise_init
struct ParallelReport(ImplicitlyCopyable):
    var status: TaskStatus
    var winner: Int
    var accepted: Int
    var cleanup_failures: Int


@fieldwise_init
struct DriverJob[Op: PendingOperation](ParallelJob, UnsafeAuditedCapture):
    """Drive an admitted operation on a native worker; A/E stays in observer.

    Polling must be cooperative; a blocking poll delays cancellation sampling.
    Native provider failure is separate from the operation's typed E.
    """

    var driver: RunDriver[Self.Op]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: RunDriver owns pending/context/completion leases. Only the
        # recursively checked operation and payloads are application supplied.
        require_owned_capture[Self.Op]()
        require_owned_capture[Self.Op.A]()
        require_owned_capture[Self.Op.E]()

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        var task = create_raising_task(
            _drive_parallel_job(self.driver, cancellation)
        )
        try:
            return task^.wait()
        except:
            return self._settle_transport_loss()

    def _settle_transport_loss(mut self) -> TaskStatus:
        # Native wait has retired its task borrow. Settle accepted ownership
        # before publishing to the observer, retaining the provider loss status.
        self.driver.request_cancel()
        if not self.driver._settled:
            var outcome = (
                self.driver._pending.value()
                .value()
                .settle_driver_loss_outcome()
            )
            self.driver._publish(outcome^)
        return .worker_lost


__async def _drive_parallel_job[
    Op: PendingOperation, origin: ImmOrigin
](
    mut driver: RunDriver[Op], cancellation: CancellationView[origin]
) raises -> TaskStatus:
    while True:
        if cancellation.is_requested():
            driver.request_cancel()
        if driver.poll():
            return .success
        # The explicit native task wait retains this coroutine until terminal.
        # Each yielded turn also samples cancellation for providers without wakes.
        _suspend_async(_schedule_resume)


@fieldwise_init
struct _ParallelCapture[C: Movable & Deinitable, P: FailurePolicy & Deinitable](
    Movable
):
    var input: Self.C
    var selected_width: Optional[PositiveWidth]


trait CpuExecutor(Movable):
    """CPU execution provider contract for parallel compute jobs."""

    def available_workers(self) -> Int:
        ...


trait BlockingExecutor(Movable):
    """Blocking execution provider contract for isolated blocking work."""

    def available_workers(self) -> Int:
        ...


trait HasCpuExecutor(Movable):
    """Environment capability selecting a CPU executor."""

    comptime Executor: CpuExecutor

    def cpu_executor(ref self) -> ref[self] Self.Executor:
        ...


trait HasBlockingExecutor(Movable):
    """Environment capability selecting a blocking executor."""

    comptime Executor: BlockingExecutor

    def blocking_executor(ref self) -> ref[self] Self.Executor:
        ...


trait TaskSpawner(Movable):
    """Structured task spawning provider contract."""

    def available_lanes(self) -> Int:
        ...


@fieldwise_init
struct ScheduledJob[Job: ParallelJob](Movable, UnsafeAuditedCapture):
    """Admitted job scheduled on an explicit CPU or blocking provider."""

    var _job: Self.Job

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Job]()

    def into_job(deinit self) -> Self.Job:
        return self._job^


@fieldwise_init
struct ScheduledTask[Op: PendingOperation](Movable, UnsafeAuditedCapture):
    """Admitted pending operation scheduled onto a structured task spawner."""

    var _driver: RunDriver[Self.Op]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Op.A]()
        require_owned_capture[Self.Op.E]()

    def request_cancel(mut self):
        self._driver.request_cancel()

    def poll(mut self) -> Bool:
        return self._driver.poll()

    def into_driver(deinit self) -> RunDriver[Self.Op]:
        return self._driver^
