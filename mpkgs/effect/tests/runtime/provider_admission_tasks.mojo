"""Admitted tasks and jobs retire real payloads before provider drain."""
from std.atomic import Atomic
from std.testing import assert_equal, assert_false, assert_true
from effect.memory.storage import PreparedMemory, SharedSlot, SlotLease
from effect.runtime.admission.prepared import PreparedProviderAdmission
from effect.runtime.admission.permits import (
    PreparedCapacityPermit,
    PreparedDriverPermit,
)
from effect.runtime.admission.drain import PreparedProviderDrain
from effect.runtime.admission.tasks import (
    AdmittedTask,
    AdmittedJob,
    admit_task,
    admit_task_with_settlement,
    admit_job,
    admit_job_with_settlement,
)
from effect.runtime.admission.settlement import Settlement
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.parallel import ParallelJob, CancellationView, TaskStatus
from effect.core.outcome import Outcome


@fieldwise_init
struct Facts(Movable):
    var drops: Atomic[Int64]
    var interrupts: Atomic[Int64]
    var losses: Atomic[Int64]
    var executions: Atomic[Int64]
    var drained_before_drop: Atomic[Int64]
    var active_at_drop: Atomic[Int64]
    var active_at_completion: Atomic[Int64]


def facts(memory: PreparedMemory) raises -> SharedSlot[Facts]:
    return (
        memory.reserve[Facts]()
        .initialize(
            Facts(
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](-1),
            )
        )
        .share()
    )


@fieldwise_init
struct NativePending(PendingOperation):
    comptime A = SlotLease[Int]
    comptime E = Int
    var value: Optional[SlotLease[Int]]
    var events: SharedSlot[Facts]
    var drain: PreparedProviderDrain
    var admission: PreparedProviderAdmission
    var settlement: Optional[Settlement]
    var started: Bool
    var interrupted: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Int]]:
        if not self.started:
            self.started = True
            if self.settlement:
                self.settlement.value().release()
            return None
        if self.interrupted:
            return Outcome[Self.A, Int].failure(71)
        return Outcome[Self.A, Int].success(self.value.take())

    def request_interrupt(mut self):
        self.interrupted = True
        _ = self.events._unsafe_mut_pointer()[].interrupts.fetch_add(1)

    def cancelled(self) -> Int:
        return 71

    def driver_lost(self) -> Int:
        return 72

    def settle_driver_loss(mut self) -> Int:
        _ = self.events._unsafe_mut_pointer()[].losses.fetch_add(1)
        return 72

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Int]:
        _ = self.events._unsafe_mut_pointer()[].losses.fetch_add(1)
        return Outcome[Self.A, Int].success(self.value.take())

    def __deinit__(deinit self):
        var context = RunContext()
        if self.drain.poll_ready(context):
            self.events._unsafe_mut_pointer()[].drained_before_drop.store(1)
        self.events._unsafe_mut_pointer()[].active_at_drop.store(
            Int64(self.admission.active())
        )
        _ = self.value^
        _ = self.settlement^
        _ = self.events._unsafe_mut_pointer()[].drops.fetch_add(1)
        _ = self.drain^
        _ = self.admission^
        _ = self.events^


def verify_task_terminal(cancel: Bool) raises:
    var size = PreparedProviderAdmission.nested_storage_bytes(2)
    var root = PreparedMemory(1, size)
    var admission = PreparedProviderAdmission.prepare(root, 1, 2)
    var drain = admission.admit_drain()
    var memory = PreparedMemory(8, 4096)
    var events = facts(memory)
    var value = memory.reserve[Int]().initialize(43)
    var operation = NativePending(
        value^,
        events.try_clone(),
        admission.admit_drain(),
        admission.try_clone(),
        None,
        False,
        False,
    )
    var task, observer = admit_task(memory, admission.admit(), operation^)
    var context = RunContext()
    assert_equal(admission.active(), 1)
    assert_false(task.poll())
    if cancel:
        task.request_cancel()
        task.request_cancel()
    admission.stop_now()
    assert_false(drain.poll_ready(context))
    assert_true(task.poll())
    var outcome = observer.poll()
    assert_true(Bool(outcome))
    assert_equal(admission.active(), 0)
    assert_equal(events.value().drops.load(), Int64(1))
    assert_equal(events.value().drained_before_drop.load(), Int64(0))
    assert_equal(events.value().active_at_drop.load(), Int64(0))
    assert_true(drain.poll_ready(context))
    var result = outcome.take()
    if cancel:
        var failure = 0
        try:
            _ = result^.take()
        except error:
            failure = error
        assert_equal(failure, 71)
        assert_equal(events.value().interrupts.load(), Int64(1))
    else:
        var retained = result^.take()
        assert_equal(retained.value(), 43)
        _ = retained^
    assert_true(task.poll())
    _ = task^
    assert_equal(events.value().drops.load(), Int64(1))
    _ = observer^
    _ = events^
    assert_equal(memory.usage().active, 0)
    _ = drain^
    _ = admission^
    assert_equal(root.usage().active, 0)


def verify_task_loss() raises:
    var size = PreparedProviderAdmission.nested_storage_bytes(2)
    var root = PreparedMemory(1, size)
    var admission = PreparedProviderAdmission.prepare(root, 1, 2)
    var drain = admission.admit_drain()
    var memory = PreparedMemory(8, 4096)
    var events = facts(memory)
    var value = memory.reserve[Int]().initialize(47)
    var operation = NativePending(
        value^,
        events.try_clone(),
        admission.admit_drain(),
        admission.try_clone(),
        None,
        False,
        False,
    )
    var task, observer = admit_task(memory, admission.admit(), operation^)
    var context = RunContext()
    assert_false(task.poll())
    admission.stop_now()
    assert_false(drain.poll_ready(context))
    _ = task^
    var outcome = observer.poll()
    assert_true(Bool(outcome))
    var retained = outcome.take().take()
    assert_equal(retained.value(), 47)
    assert_equal(events.value().losses.load(), Int64(1))
    assert_equal(events.value().drops.load(), Int64(1))
    assert_equal(events.value().drained_before_drop.load(), Int64(0))
    assert_equal(events.value().active_at_drop.load(), Int64(1))
    assert_equal(admission.active(), 0)
    assert_true(drain.poll_ready(context))
    _ = retained^
    _ = observer^
    _ = events^
    assert_equal(memory.usage().active, 0)
    _ = drain^
    _ = admission^
    assert_equal(root.usage().active, 0)


def verify_task_execution() raises:
    var size = PreparedProviderAdmission.nested_storage_bytes(2)
    var root = PreparedMemory(1, size)
    var admission = PreparedProviderAdmission.prepare(root, 1, 2)
    var drain = admission.admit_drain()
    var memory = PreparedMemory(16, 4096)
    var events = facts(memory)
    var value = memory.reserve[Int]().initialize(53)
    var operation = NativePending(
        value^,
        events.try_clone(),
        admission.admit_drain(),
        admission.try_clone(),
        None,
        False,
        False,
    )
    var task, observer = admit_task(memory, admission.admit(), operation^)
    task.enable_wakes(memory)
    admission.stop_now()
    var cancellation = Atomic[Int64](0)
    var view = CancellationView(Pointer(to=cancellation).as_imm())
    assert_true(task.execute(view) == TaskStatus.success)
    var outcome = observer.poll()
    assert_true(Bool(outcome))
    var retained = outcome.take().take()
    assert_equal(retained.value(), 53)
    var context = RunContext()
    assert_equal(events.value().drops.load(), Int64(1))
    assert_equal(events.value().drained_before_drop.load(), Int64(0))
    assert_equal(events.value().active_at_drop.load(), Int64(0))
    assert_equal(admission.active(), 0)
    assert_true(drain.poll_ready(context))
    _ = task^
    _ = retained^
    _ = observer^
    _ = events^
    assert_equal(memory.usage().active, 0)
    _ = drain^
    _ = admission^
    assert_equal(root.usage().active, 0)


def verify_body_settlement() raises:
    var size = PreparedProviderAdmission.nested_storage_bytes(2)
    var root = PreparedMemory(1, size)
    var admission = PreparedProviderAdmission.prepare(root, 1, 2)
    var drain = admission.admit_drain()
    var memory = PreparedMemory(8, 4096)
    var events = facts(memory)
    var value = memory.reserve[Int]().initialize(59)
    var settlement = Settlement.prepare(memory)
    var operation = NativePending(
        value^,
        events.try_clone(),
        admission.admit_drain(),
        admission.try_clone(),
        settlement.try_clone(),
        False,
        False,
    )
    var task, observer = admit_task_with_settlement(
        memory, admission.admit(), operation^, settlement^
    )
    assert_equal(admission.active(), 1)
    assert_false(task.poll())
    assert_equal(admission.active(), 0)
    assert_equal(events.value().drops.load(), Int64(0))
    assert_false(observer.is_ready())
    var replacement = admission.admit()
    assert_equal(admission.active(), 1)
    _ = replacement^
    assert_equal(admission.active(), 0)
    admission.stop_now()
    var context = RunContext()
    assert_false(drain.poll_ready(context))
    assert_true(task.poll())
    var outcome = observer.poll()
    assert_true(Bool(outcome))
    var retained = outcome.take().take()
    assert_equal(retained.value(), 59)
    assert_equal(events.value().drops.load(), Int64(1))
    assert_equal(events.value().active_at_drop.load(), Int64(0))
    assert_equal(events.value().drained_before_drop.load(), Int64(0))
    assert_true(drain.poll_ready(context))
    _ = task^
    _ = retained^
    _ = observer^
    _ = events^
    assert_equal(memory.usage().active, 0)
    _ = drain^
    _ = admission^
    assert_equal(root.usage().active, 0)


@fieldwise_init
struct Job(ParallelJob):
    var events: SharedSlot[Facts]
    var drain: PreparedProviderDrain
    var admission: PreparedProviderAdmission
    var settlement: Optional[Settlement]

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        if self.settlement:
            self.settlement.value().release()
            self.events._unsafe_mut_pointer()[].active_at_completion.store(
                Int64(self.admission.active())
            )
        _ = self.events._unsafe_mut_pointer()[].executions.fetch_add(1)
        return .job_failed

    def __deinit__(deinit self):
        var context = RunContext()
        if self.drain.poll_ready(context):
            self.events._unsafe_mut_pointer()[].drained_before_drop.store(1)
        self.events._unsafe_mut_pointer()[].active_at_drop.store(
            Int64(self.admission.active())
        )
        _ = self.events._unsafe_mut_pointer()[].drops.fetch_add(1)
        _ = self.drain^
        _ = self.settlement^
        _ = self.admission^
        _ = self.events^


def verify_job(execute: Bool) raises:
    var size = PreparedProviderAdmission.nested_storage_bytes(2)
    var root = PreparedMemory(1, size)
    var admission = PreparedProviderAdmission.prepare(root, 1, 2)
    var drain = admission.admit_drain()
    var memory = PreparedMemory(2, 512)
    var events = facts(memory)
    var settlement = Settlement.prepare(memory)
    var body = Job(
        events.try_clone(),
        admission.admit_drain(),
        admission.try_clone(),
        settlement.try_clone(),
    )
    var job: AdmittedJob[Job]
    if execute:
        job = admit_job_with_settlement(admission.admit(), body^, settlement^)
    else:
        _ = settlement^
        job = admit_job(admission.admit(), body^)
    var context = RunContext()
    admission.stop_now()
    assert_false(drain.poll_ready(context))
    if execute:
        var cancellation = Atomic[Int64](0)
        var view = CancellationView(Pointer(to=cancellation).as_imm())
        assert_true(job.execute(view) == TaskStatus.job_failed)
        assert_equal(admission.active(), 0)
        assert_equal(events.value().drops.load(), Int64(1))
        assert_true(drain.poll_ready(context))
        assert_true(job.execute(view) == TaskStatus.job_failed)
    _ = job^
    assert_equal(events.value().executions.load(), Int64(1 if execute else 0))
    assert_equal(
        events.value().active_at_completion.load(), Int64(0 if execute else -1)
    )
    assert_equal(events.value().drops.load(), Int64(1))
    assert_equal(events.value().drained_before_drop.load(), Int64(0))
    assert_equal(
        events.value().active_at_drop.load(), Int64(0 if execute else 1)
    )
    assert_equal(admission.active(), 0)
    assert_true(drain.poll_ready(context))
    _ = events^
    assert_equal(memory.usage().active, 0)
    _ = drain^
    _ = admission^
    assert_equal(root.usage().active, 0)


def main() raises:
    comptime assert not conforms_to(PreparedCapacityPermit, Copyable)
    comptime assert not conforms_to(PreparedDriverPermit, Copyable)
    comptime assert not conforms_to(AdmittedTask[NativePending], Copyable)
    comptime assert not conforms_to(AdmittedJob[Job], Copyable)
    verify_task_terminal(False)
    verify_task_terminal(True)
    verify_task_loss()
    verify_task_execution()
    verify_body_settlement()
    verify_job(True)
    verify_job(False)
