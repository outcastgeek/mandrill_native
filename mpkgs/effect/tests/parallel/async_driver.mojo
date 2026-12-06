from effect.runtime.max_cpu import empty_cleanup
from std.time import sleep, monotonic
from std.runtime import parallelism_level
from max.gpu.host import DeviceContext
from std.atomic import Atomic
from std.builtin._coroutine import _coro_resume_fn
from std.testing import assert_equal, assert_true
from effect.core.computation import HasMemory
from effect.memory.storage import (
    MemoryError,
    PreparedMemory,
    SharedSlot,
    SlotLease,
)
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.runtime.async_run import (
    PendingOperation,
    RunContext,
    RunObserver,
    owned_run,
)
from effect.runtime.parallel import (
    CancellationView,
    TaskStatus,
    ParallelJob,
    ParallelReport,
    DriverJob,
    PositiveWidth,
)
from effect.runtime.max_cpu import (
    MAXCPUProvider,
    MAXParallelOperation,
    MAXScopedFiber,
    HasMAXTaskProvider,
    HasMAXBlockingProvider,
    task_pending_effect,
    blocking_pending_effect,
    fork_scoped,
)


@fieldwise_init
struct Gate(Movable):
    var entered: Atomic[Int64]
    var open: Atomic[Int64]


@fieldwise_init
struct Op(PendingOperation):
    comptime A = Int
    comptime E = Int
    var gate: SharedSlot[Gate]

    def poll(mut self, mut context: RunContext) -> Optional[Outcome[Int, Int]]:
        var gate = self.gate._unsafe_mut_pointer()
        gate[].entered.store(1)
        if context.interrupted():
            return Outcome[Int, Int].failure(11)
        if gate[].open.load() == 0:
            return None
        return Outcome[Int, Int].success(42)

    def cancelled(self) -> Int:
        return 11

    def driver_lost(self) -> Int:
        return 12


__async def observe(mut observer: RunObserver[Int, Int], mut observed: Bool):
    var result = __await observer
    if case .some(var outcome) = result^:
        observed = outcome.is_success()


struct Policy(FailurePolicy):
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
    var jobs: SlotLease[Array[DriverJob[Op], 1]], report: ParallelReport
) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(0)


comptime Child = MAXParallelOperation[
    DriverJob[Op],
    Int,
    Policy,
    1,
    1,
    finish,
    empty_cleanup[DriverJob[Op], Int, 1],
]


def exercise(memory: PreparedMemory) raises:
    var reservation = memory.reserve[Gate]()
    var gate = (
        reservation
        ^.initialize(Gate(Atomic(Int64(0)), Atomic(Int64(0)))).share()
    )
    var operation = Op(gate.try_clone())
    var (driver, observer) = owned_run(memory, operation^)
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var provider = MAXCPUProvider[1](contexts^, memory)
    var reserved = memory.reserve[Array[DriverJob[Op], 1]]()
    var jobs: Array[DriverJob[Op], 1] = [DriverJob[Op](driver^)]
    var observed = False

    def control[
        origin: MutOrigin
    ](mut fiber: MAXScopedFiber[Child, origin]) {
        mut observer, gate, mut observed
    }:
        var shared = gate._unsafe_mut_pointer()
        var deadline = monotonic() + 5_000_000_000
        while shared[].entered.load() == 0 and monotonic() < deadline:
            if fiber.poll():
                return
            sleep(0.000001)
        if shared[].entered.load() == 0:
            shared[].open.store(1)
            fiber.interrupt()
            return
        var waiting = observe(observer, observed)
        waiting._set_noop_callback()
        _coro_resume_fn(waiting._handle)
        shared[].open.store(1)
        fiber.join()
        waiting^._unsafe_force_deinit()

    var result = fork_scoped[
        DriverJob[Op], Int, Policy, finish, empty_cleanup[DriverJob[Op], Int, 1]
    ](provider, reserved^.initialize(jobs^), memory, Policy(), control)
    if parallelism_level() > 1:
        assert_equal(result^.take(), 0)
        assert_true(observed)
        assert_equal(observer.publication_count(), 1)
    else:
        assert_true(result.is_failure())


@fieldwise_init
struct WorkerRoles(HasMAXBlockingProvider, HasMAXTaskProvider, HasMemory):
    comptime task_width = 2
    comptime blocking_width = 2
    var region: PreparedMemory
    var tasks: MAXCPUProvider[2]
    var blocking: MAXCPUProvider[2]
    var task_observer: Optional[RunObserver[Int, Int]]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.region

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.tasks

    def blocking_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.blocking


@fieldwise_init
struct RoleJob(ParallelJob):
    var value: Int

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin],) -> TaskStatus:
        self.value += 1
        return .success


def memory_error(error: MemoryError) -> Int:
    return -error.code


def make_role_job(
    value: Int,
    mut env: WorkerRoles,
) -> Outcome[SlotLease[Array[RoleJob, 1]], Int]:
    comptime Jobs = SlotLease[Array[RoleJob, 1]]
    try:
        var slot = env.memory().reserve[Array[RoleJob, 1]]()
        return Outcome[Jobs, Int].success(slot^.initialize([RoleJob(value)]))
    except error:
        return Outcome[Jobs, Int].failure(memory_error(error))


def finish_role_job(
    var jobs: SlotLease[Array[RoleJob, 1]],
    report: ParallelReport,
) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(jobs.value()[0].value)


def make_task_job(
    input: NoneType,
    mut env: WorkerRoles,
) -> Outcome[SlotLease[Array[DriverJob[Op], 1]], Int]:
    comptime Jobs = SlotLease[Array[DriverJob[Op], 1]]
    try:
        var jobs = env.region.reserve[Array[DriverJob[Op], 1]]()
        var gate = (
            env.region.reserve[Gate]()
            .initialize(Gate(Atomic(Int64(0)), Atomic(Int64(1))))
            .share()
        )
        var driver, observer = owned_run(env.region, Op(gate^))
        env.task_observer = observer^
        return Outcome[Jobs, Int].success(
            jobs^.initialize([DriverJob[Op](driver^)])
        )
    except error:
        return Outcome[Jobs, Int].failure(memory_error(error))


def exercise_selected_roles(memory: PreparedMemory) raises:
    var task_contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var blocking_contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var env = WorkerRoles(
        memory.try_clone(),
        MAXCPUProvider[2](task_contexts^, memory),
        MAXCPUProvider[2](blocking_contexts^, memory),
        None,
    )
    var recipes = PreparedMemory(4, 2048)
    var width = PositiveWidth(1)
    var task = task_pending_effect[
        NoneType,
        Op,
        Int,
        Policy,
        WorkerRoles,
        1,
        make_task_job,
        finish,
        empty_cleanup[DriverJob[Op], Int, 1],
        memory_error,
    ](None, Policy(), recipes, selected_width=width)
    var blocking = blocking_pending_effect[
        Int,
        RoleJob,
        Int,
        Policy,
        WorkerRoles,
        1,
        make_role_job,
        finish_role_job,
        empty_cleanup[RoleJob, Int, 1],
        memory_error,
    ](41, Policy(), recipes, selected_width=width)
    assert_equal(env.tasks.submitted(), 0)
    assert_equal(env.blocking.submitted(), 0)
    assert_equal(task.run(env, Policy()).take(), 0)
    assert_equal(env.tasks.submitted(), 1)
    assert_equal(env.blocking.submitted(), 0)
    var observer = env.task_observer.take()
    var result = observer.poll()
    assert_true(Bool(result))
    assert_equal(result.take().take(), 42)
    assert_equal(blocking.run(env, Policy()).take(), 42)
    assert_equal(env.tasks.submitted(), 1)
    assert_equal(env.blocking.submitted(), 1)
    print(
        "Effect task and blocking recipes used their selected providers: PASS"
    )


def main() raises:
    var memory = PreparedMemory(12, 4096)
    exercise(memory)
    if parallelism_level() > 1:
        exercise_selected_roles(memory)
    assert_equal(memory.usage().active, 0)
    print(
        "MAX worker drives admitted pending operation; native await observes"
        " once; records retire: PASS"
    )
