"""Admission ownership around the existing operation driver and native job roles."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import Outcome
from ...memory.storage import PreparedMemory, MemoryError
from ..poll import PendingOperation, RunContext
from ..async_run import RunDriver, RunObserver, owned_run
from ..parallel import ParallelJob, DriverJob, CancellationView, TaskStatus
from .permits import (
    PreparedAdmissionPermit,
    PreparedCapacityPermit,
    PreparedDriverPermit,
)
from .settlement import Settlement


struct _CapacityTask[Op: PendingOperation](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = Self.Op.A
    comptime E = Self.Op.E
    var operation: Self.Op
    var settlement: Settlement

    def __init__(out self, var operation: Self.Op, var settlement: Settlement):
        require_owned_capture[Self.Op]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        self.operation = operation^
        self.settlement = settlement^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Op]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Settlement]()

    def __deinit__(deinit self):
        # Loss destroys body state before returning capacity to admission.
        _ = self.operation^
        self.settlement.release()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        var ready = self.operation.poll(context)
        if ready:
            # Normal settlement returns capacity before the driver destroys Op.
            self.settlement.release()
        return ready^

    def request_interrupt(mut self):
        self.operation.request_interrupt()

    def cancelled(self) -> Self.E:
        return self.operation.cancelled()

    def driver_lost(self) -> Self.E:
        return self.operation.driver_lost()

    def settle_driver_loss(mut self) -> Self.E:
        return self.operation.settle_driver_loss()

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        return self.operation.settle_driver_loss_outcome()


struct AdmittedTask[Op: PendingOperation](ParallelJob, UnsafeAuditedCapture):
    """Poll an existing driver or submit this same owner as a native job.

    The independent RunObserver owns complete typed outcomes. Driver drain is
    signalled only after operation destruction and outcome publication finish.
    """

    var _job: Optional[DriverJob[_CapacityTask[Self.Op]]]
    var _driver: PreparedDriverPermit
    var _status: TaskStatus

    def __init__(
        out self,
        var driver: RunDriver[_CapacityTask[Self.Op]],
        var permit: PreparedDriverPermit,
    ):
        require_owned_capture[Self.Op]()
        require_owned_capture[Self.Op.A]()
        require_owned_capture[Self.Op.E]()
        self._job = DriverJob[_CapacityTask[Self.Op]](driver^)
        self._driver = permit^
        self._status = .success

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[DriverJob[_CapacityTask[Self.Op]]]()
        require_owned_capture[PreparedDriverPermit]()

    def __deinit__(deinit self):
        if case .some(ref job) = self._job:
            if not job.driver._settled:
                # Existing native-loss settlement preserves a joined success
                # as well as failure, then destroys Op before publication.
                _ = job._settle_transport_loss()
        _ = self._job^
        self._driver.retire()

    def request_cancel(mut self):
        if case .some(ref job) = self._job:
            job.driver.request_cancel()

    def enable_wakes(mut self, memory: PreparedMemory) raises MemoryError:
        """Admit the existing driver's readiness in the same selected memory."""
        if case .some(ref job) = self._job:
            job.driver.enable_wakes(memory)
            return
        raise MemoryError(MemoryError.Closed)

    @inline(.always)
    def __await__(mut self) -> Bool:
        if case .some(ref job) = self._job:
            return job.driver.__await__()
        return True

    def poll(mut self) -> Bool:
        if case .some(ref job) = self._job:
            if not job.driver.poll():
                return False
        self._job = None
        self._driver.retire()
        return True

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin],) -> TaskStatus:
        if case .some(ref job) = self._job:
            self._status = job.execute(cancellation)
        self._job = None
        self._driver.retire()
        return self._status


def admit_task[
    Op: PendingOperation
](
    memory: PreparedMemory,
    var permit: PreparedAdmissionPermit,
    var operation: Op,
) raises MemoryError -> Tuple[AdmittedTask[Op], RunObserver[Op.A, Op.E]]:
    """Admit driver storage without polling business work or choosing a provider.
    """
    var settlement: Settlement
    try:
        settlement = Settlement.prepare(memory)
    except error:
        _ = operation^
        _ = permit^
        raise error^
    return admit_task_with_settlement(memory, permit^, operation^, settlement^)


def admit_task_with_settlement[
    Op: PendingOperation
](
    memory: PreparedMemory,
    var permit: PreparedAdmissionPermit,
    var operation: Op,
    var settlement: Settlement,
) raises MemoryError -> Tuple[AdmittedTask[Op], RunObserver[Op.A, Op.E]]:
    """Share one settlement with a body that already owns its checked clone.

    Prepare an empty Settlement, clone it into Op, then pass that same empty
    settlement here. Installing the capacity permit precedes any operation poll.
    """
    var capacity, driver = permit^.split()
    try:
        settlement.set_permit(capacity^)
    except error:
        _ = operation^
        _ = driver^
        raise error^
    var running, observer = owned_run(
        memory, _CapacityTask[Op](operation^, settlement^)
    )
    return (AdmittedTask[Op](running^, driver^), observer^)


struct AdmittedJob[J: ParallelJob](ParallelJob, UnsafeAuditedCapture):
    """Own a synchronous job through execution/destruction and driver retirement.

    J is destroyed after execute returns. Typed outputs must have independent
    admitted observation custody; DriverJob already supplies that arrangement.
    The returned TaskStatus remains available on repeated execute calls.
    """

    var _job: Optional[Self.J]
    var _capacity: Optional[PreparedCapacityPermit]
    var _settlement: Optional[Settlement]
    var _driver: PreparedDriverPermit
    var _status: TaskStatus

    def __init__(
        out self,
        var job: Self.J,
        var capacity: PreparedCapacityPermit,
        var driver: PreparedDriverPermit,
    ):
        require_owned_capture[Self.J]()
        self._job = job^
        self._capacity = capacity^
        self._settlement = None
        self._driver = driver^
        self._status = .success

    def __init__(
        out self,
        var job: Self.J,
        var settlement: Settlement,
        var driver: PreparedDriverPermit,
    ):
        require_owned_capture[Self.J]()
        self._job = job^
        self._capacity = None
        self._settlement = settlement^
        self._driver = driver^
        self._status = .success

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.J]()
        require_owned_capture[PreparedCapacityPermit]()
        require_owned_capture[Settlement]()
        require_owned_capture[PreparedDriverPermit]()

    def _retire_capacity(mut self):
        if case .some(ref capacity) = self._capacity:
            capacity.retire()
        if case .some(ref settlement) = self._settlement:
            settlement.release()

    def __deinit__(deinit self):
        self._job = None
        self._retire_capacity()
        self._driver.retire()

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin],) -> TaskStatus:
        if self._job:
            var job = self._job.take()
            self._status = job.execute(cancellation)
            _ = job^
        self._retire_capacity()
        self._driver.retire()
        return self._status


def admit_job[
    J: ParallelJob
](var permit: PreparedAdmissionPermit, var job: J,) -> AdmittedJob[J]:
    var capacity, driver = permit^.split()
    return AdmittedJob[J](job^, capacity^, driver^)


def admit_job_with_settlement[
    J: ParallelJob
](
    var permit: PreparedAdmissionPermit,
    var job: J,
    var settlement: Settlement,
) raises MemoryError -> AdmittedJob[J]:
    """Let J's existing completion body release capacity before publishing.

    J must already own a clone of this empty prepared settlement. Execute or
    destruction still releases any remaining capacity before driver retirement.
    """
    var capacity, driver = permit^.split()
    try:
        settlement.set_permit(capacity^)
    except error:
        _ = job^
        _ = driver^
        raise error^
    return AdmittedJob[J](job^, settlement^, driver^)
