from effect.runtime.max_cpu import empty_cleanup
from max.gpu.host import DeviceContext
from std.atomic import Atomic
from std.time import sleep, monotonic
from std.runtime import parallelism_level
from std.testing import assert_equal, assert_true
from effect.memory.storage import (
    MemoryError,
    PreparedMemory,
    SlotLease,
    SharedSlot,
)
from effect import HasMemory, ScopeOwner
from effect.scope import ScopeFinalization, ScopedFiber
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.wake import _RunWake
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    FailureReason,
    PrimaryOutcome,
    CleanupFailure,
    classify,
)
from effect.runtime.parallel import (
    ParallelJob,
    CancellationView,
    TaskStatus,
    ParallelReport,
)
from effect.runtime.max_cpu import (
    MAXCPUProvider,
    MAXParallelOperation,
    MAXScopedFiber,
    HasMAXTaskProvider,
    fork_scoped,
    fork_task,
)


@fieldwise_init
struct Gate(Movable):
    var started: Atomic[Int64]
    var released: Atomic[Int64]


@fieldwise_init
struct Job(ParallelJob):
    var gate: SharedSlot[Gate]

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        var gate = self.gate._unsafe_mut_pointer()
        gate[].started.store(1)
        while not cancellation.is_requested():
            sleep(0.000001)
        gate[].released.store(1)
        return .interrupted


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
    var jobs: SlotLease[Array[Job, 1]], report: ParallelReport
) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(42)


comptime Child = MAXParallelOperation[
    Job, Int, Policy, 1, 1, finish, empty_cleanup[Job, Int, 1]
]


def exercise[closed: Bool = False](memory: PreparedMemory) raises:
    var reserved = memory.reserve[Gate]()
    var gate = (
        reserved^.initialize(Gate(Atomic(Int64(0)), Atomic(Int64(0)))).share()
    )
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var provider = MAXCPUProvider[1](contexts^, memory)
    comptime if closed:
        provider.close()
    var slot = memory.reserve[Array[Job, 1]]()
    var jobs: Array[Job, 1] = [Job(gate.try_clone())]
    var control_calls = 0

    def control[
        origin: MutOrigin
    ](mut fiber: MAXScopedFiber[Child, origin]) {gate, mut control_calls}:
        control_calls += 1
        comptime if not closed:
            var pointer = gate._unsafe_mut_pointer()
            var deadline = monotonic() + 5_000_000_000
            while pointer[].started.load() == 0 and monotonic() < deadline:
                sleep(0.000001)
            fiber.interrupt()

    var result = fork_scoped[
        Job, Int, Policy, finish, empty_cleanup[Job, Int, 1]
    ](provider, slot^.initialize(jobs^), memory, Policy(), control)
    assert_true(result.is_failure())
    try:
        _ = result^.take()
    except error:
        if closed:
            assert_equal(error, 102)
        elif parallelism_level() > 1:
            assert_equal(error, 91)
        else:
            assert_equal(error, 101)
    assert_equal(
        control_calls, 1 if not closed and parallelism_level() > 1 else 0
    )
    if not closed and parallelism_level() > 1:
        var started = gate._unsafe_mut_pointer()[].started.load()
        assert_true(started == 0 or started == 1)
        assert_equal(gate._unsafe_mut_pointer()[].released.load(), started)
        if started == 0:
            # MAX may reuse a pool requiring main-thread donation. The
            # blocking join must drive and retire the canceled queued callback.
            print("scoped callback canceled before entry; joined via MAX await")
        else:
            print("scoped running callback released before result delivery")


def release_after_child(
    var gate: SharedSlot[Gate],
    primary: PrimaryOutcome[Int],
) raises FailureReason[Int]:
    var state = gate._unsafe_mut_pointer()
    if state[].released.load() != 1:
        raise FailureReason[Int].expected(411)


@fieldwise_init
struct TaskEnvironment(HasMAXTaskProvider, HasMemory):
    comptime task_width = 1
    var storage: PreparedMemory
    var tasks: MAXCPUProvider[1]
    var gate: SharedSlot[Gate]
    var factories: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def task_provider(ref self) -> ref[self] MAXCPUProvider[1]:
        return self.tasks


def make_task(
    input: NoneType, mut env: TaskEnvironment
) -> Outcome[SlotLease[Array[Job, 1]], Int]:
    env.factories += 1
    comptime Result = Outcome[SlotLease[Array[Job, 1]], Int]
    try:
        var reservation = env.memory().reserve[Array[Job, 1]]()
        var jobs: Array[Job, 1] = [Job(env.gate.try_clone())]
        return Result.success(reservation^.initialize(jobs^))
    except error:
        return Result.failure(error.code)


def exercise_dynamic[
    join_child: Bool = False,
    closed: Bool = False,
    parent_cancel: Bool = False,
](memory: PreparedMemory) raises:
    var cell = memory.reserve[Gate]()
    var gate = (
        cell^.initialize(Gate(Atomic(Int64(0)), Atomic(Int64(0)))).share()
    )
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var env = TaskEnvironment(
        memory.try_clone(),
        MAXCPUProvider[1](contexts^, memory),
        gate.try_clone(),
        0,
    )
    var scope = ScopeOwner[Int](suspending_releases=True)
    var context = RunContext()
    comptime launch = fork_task[
        NoneType,
        Job,
        Int,
        Policy,
        TaskEnvironment,
        make_task,
        finish,
        empty_cleanup[Job, Int, 1],
    ]

    comptime if closed:
        env.tasks.close()
        var before = memory.usage().active
        var code = 0
        try:
            _ = launch(None, env, scope, context)
        except error:
            code = classify[Policy](error^, Policy())
        assert_equal(code, 102)
        assert_equal(env.factories, 0)
        assert_equal(env.tasks.submitted(), 0)
        assert_equal(memory.usage().active, before)
        _ = env
        _ = context
        return

    def acquire() raises FailureReason[Int] {gate} -> SharedSlot[Gate]:
        try:
            return gate.try_clone()
        except error:
            raise FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )

    try:
        var view = scope.acquire_outcome(memory, acquire, release_after_child)
        _ = view^
    except:
        raise Error("scope did not admit resource")

    var deadline = monotonic() + 5_000_000_000
    var initially_pending: Bool
    var entered: Bool
    var released_before_poll = False
    var joined: Optional[Outcome[Int, FailureReason[Int]]] = None
    try:
        var fiber = launch(None, env, scope, context)
        initially_pending = not fiber.poll()
        while (
            gate._unsafe_mut_pointer()[].started.load() == 0
            and monotonic() < deadline
        ):
            sleep(0.000001)
        entered = gate._unsafe_mut_pointer()[].started.load() == 1
        comptime if parent_cancel:
            context.request_cancel()
            while (
                gate._unsafe_mut_pointer()[].released.load() == 0
                and monotonic() < deadline
            ):
                sleep(0.000001)
            released_before_poll = (
                gate._unsafe_mut_pointer()[].released.load() == 1
            )
            joined = fiber.join()
        elif join_child:
            joined = fiber.interrupt_and_join()
    except:
        raise Error("scope did not admit MAX child")
    assert_true(initially_pending)
    assert_true(entered)
    assert_equal(env.factories, 1)
    assert_equal(env.tasks.submitted(), 1)
    comptime if parent_cancel:
        assert_true(released_before_poll)
    comptime if join_child or parent_cancel:
        var interrupted = False
        if case .some(var result) = joined^:
            try:
                _ = result^.take()
            except reason:
                interrupted = reason.is_interrupted()
        assert_true(interrupted)
        assert_equal(gate._unsafe_mut_pointer()[].released.load(), 1)

    var report = ScopeFinalization[Int](PrimaryOutcome[Int].succeeded())
    while not scope.poll_close(report, context):
        assert_true(monotonic() < deadline)
        sleep(0.000001)
    assert_true(not report.has_failures())


@fieldwise_init
struct Probe(PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[Int]
    var counters: SharedSlot[Gate]
    var fails: Bool

    def request_interrupt(mut self):
        _ = self.counters._unsafe_mut_pointer()[].started.fetch_add(1)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        var counters = self.counters._unsafe_mut_pointer()
        if not context.interrupted() or counters[].released.load() == 0:
            return None
        if self.fails:
            return Outcome[NoneType, Self.E].failure(Self.E.expected(73))
        return Outcome[NoneType, Self.E].failure(self.cancelled())

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(74, "test child lost"))


def refusal_matches(reason: FailureReason[Int], code: Int) -> Bool:
    return reason.visit(
        lambda (value: Int) -> Bool: False,
        lambda (value: Refusal) -> Bool: value.code == code,
        lambda () -> Bool: False,
        lambda (value: ProviderFailure) -> Bool: False,
        lambda (value: Defect) -> Bool: False,
        lambda (value: Finalization[Int]) -> Bool: False,
    )


def exercise_child_close(memory: PreparedMemory) raises:
    var cell = memory.reserve[Gate]()
    var counters = (
        cell^.initialize(Gate(Atomic(Int64(0)), Atomic(Int64(0)))).share()
    )
    var starts = 0

    def start() raises FailureReason[Int] {mut starts, counters} -> Probe:
        starts += 1
        try:
            return Probe(counters.try_clone(), starts % 2 == 0)
        except error:
            raise FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )

    var scope = ScopeOwner[Int](suspending_releases=True)
    var context = RunContext()
    # Exactly enough cells for child custody, with no room for its parent link.
    var insufficient = PreparedMemory(4, 4096)
    var refused = False
    try:
        _ = scope.fork(insufficient, context, start)
    except reason:
        refused = refusal_matches(reason, MemoryError.NoSlot)
    assert_true(refused)
    assert_equal(insufficient.usage().active, 0)
    assert_equal(starts, 0)

    try:
        _ = scope.fork(memory, context, start)
    except:
        raise Error("first child refused")

    var other = PreparedMemory(8, 4096)
    var wrong_root = False
    try:
        _ = scope.fork(other, context, start)
    except reason:
        wrong_root = refusal_matches(reason, MemoryError.InvalidLayout)
    assert_true(wrong_root)
    assert_equal(other.usage().attempts, 0)

    try:
        _ = scope.fork(memory, context, start)
    except:
        raise Error("second child refused")

    var report = ScopeFinalization[Int](PrimaryOutcome[Int].succeeded())
    assert_true(not scope.poll_close(report, context))
    assert_equal(counters._unsafe_mut_pointer()[].started.load(), 2)
    counters._unsafe_mut_pointer()[].released.store(1)
    assert_true(scope.poll_close(report, context))
    assert_equal(report.count, 1)
    var retained = 0

    def record(var failure: CleanupFailure[Int]) {mut retained}:
        retained = classify[Policy](failure^.into_reason(), Policy())

    report.drain(record)
    assert_equal(retained, 73)
    var late_refusal = False
    try:
        _ = scope.fork(memory, context, start)
    except reason:
        late_refusal = refusal_matches(reason, MemoryError.Closed)
    assert_true(late_refusal)
    assert_equal(starts, 2)

    var losing = ScopeOwner[Int](suspending_releases=True)
    try:
        _ = losing.fork(memory, context, start)
    except:
        raise Error("loss probe refused")
    # Keep this loss probe genuinely pending; an already released child can
    # acknowledge interruption on the synchronous protected poll.
    counters._unsafe_mut_pointer()[].released.store(0)
    var lost_report = losing.close_collect(PrimaryOutcome[Int].succeeded())
    assert_equal(lost_report.count, 1)
    lost_report.drain(record)
    assert_equal(retained, 274)
    counters._unsafe_mut_pointer()[].released.store(1)

    var observed = ScopeOwner[Int](suspending_releases=True)
    var child_error: Optional[Outcome[NoneType, FailureReason[Int]]]
    var joined_twice: Bool
    try:
        var fiber = observed.fork(memory, context, start)
        child_error = fiber.interrupt_and_join()
        joined_twice = Bool(fiber.join())
    except:
        raise Error("observation probe refused")
    guard case .some(var terminal) = child_error^ else:
        raise Error("expected a terminal child outcome")
    try:
        _ = terminal^.take()
    except error:
        retained = classify[Policy](error^, Policy())
    assert_equal(retained, 73)
    assert_true(not joined_twice)
    var observed_report = observed.close_collect(
        PrimaryOutcome[Int].succeeded()
    )
    assert_true(not observed_report.has_failures())


def exercise_parent_cancellation[
    protected: Bool = False
](memory: PreparedMemory) raises:
    var cell = memory.reserve[Gate]()
    var counters = (
        cell^.initialize(Gate(Atomic(Int64(0)), Atomic(Int64(0)))).share()
    )

    def start() raises FailureReason[Int] {counters} -> Probe:
        try:
            return Probe(counters.try_clone(), False)
        except error:
            raise FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )

    var scope = ScopeOwner[Int](suspending_releases=True)
    var parent = RunContext()
    comptime if protected:
        parent._wake = _RunWake.prepare(memory)
        parent.mask_depth = 1
    var first: Optional[Outcome[NoneType, FailureReason[Int]]]
    var second: Optional[Outcome[NoneType, FailureReason[Int]]]
    var gate = counters._unsafe_mut_pointer()
    var started_pending: Bool
    var cancelled_pending: Bool
    var signalled: Int64
    try:
        var one = scope.fork(memory, parent, start)
        var two = scope.fork(memory, parent, start)
        var one_started = one.poll()
        var two_started = two.poll()
        started_pending = not one_started and not two_started
        parent.request_cancel()
        var one_cancelled = one.poll()
        var two_cancelled = two.poll()
        cancelled_pending = not one_cancelled and not two_cancelled
        signalled = gate[].started.load()
        comptime if protected:
            one.request_interrupt()
            two.request_interrupt()
        gate[].released.store(1)
        first = one.join()
        second = two.join()
    except:
        raise Error("parent cancellation probe failed")
    assert_true(started_pending)
    assert_true(cancelled_pending)
    assert_equal(signalled, Int64(0 if protected else 2))
    assert_equal(gate[].started.load(), 2)

    def assert_interrupted(
        var result: Optional[Outcome[NoneType, FailureReason[Int]]],
    ) raises:
        guard case .some(var terminal) = result^ else:
            raise Error("parent cancellation left a child pending")
        var interrupted = False
        try:
            _ = terminal^.take()
        except reason:
            interrupted = reason.is_interrupted()
        assert_true(interrupted)

    assert_interrupted(first^)
    assert_interrupted(second^)
    var report = scope.close_collect(PrimaryOutcome[Int].succeeded())
    assert_true(not report.has_failures())


@fieldwise_init
struct WideTaskEnvironment(HasMAXTaskProvider, HasMemory):
    comptime task_width = 2
    var storage: PreparedMemory
    var tasks: MAXCPUProvider[2]
    var gates: Array[SharedSlot[Gate], 2]
    var factories: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.tasks


def make_wide_task(
    index: Int, mut env: WideTaskEnvironment
) -> Outcome[SlotLease[Array[Job, 1]], Int]:
    env.factories += 1
    comptime Result = Outcome[SlotLease[Array[Job, 1]], Int]
    try:
        var reservation = env.memory().reserve[Array[Job, 1]]()
        var jobs: Array[Job, 1] = [Job(env.gates[index].try_clone())]
        return Result.success(reservation^.initialize(jobs^))
    except error:
        return Result.failure(error.code)


def exercise_shared_provider(memory: PreparedMemory) raises:
    if parallelism_level() < 3:
        return
    var first_slot = memory.reserve[Gate]()
    var second_slot = memory.reserve[Gate]()
    var gates: Array[SharedSlot[Gate], 2] = [
        first_slot
        ^.initialize(Gate(Atomic(Int64(0)), Atomic(Int64(0)))).share(),
        second_slot
        ^.initialize(Gate(Atomic(Int64(0)), Atomic(Int64(0)))).share(),
    ]
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var env = WideTaskEnvironment(
        memory.try_clone(), MAXCPUProvider[2](contexts^, memory), gates^, 0
    )
    var scope = ScopeOwner[Int](suspending_releases=True)
    var context = RunContext()
    comptime launch = fork_task[
        Int,
        Job,
        Int,
        Policy,
        WideTaskEnvironment,
        make_wide_task,
        finish,
        empty_cleanup[Job, Int, 1],
    ]
    comptime ChildOp = MAXParallelOperation[
        Job, Int, Policy, 1, 2, finish, empty_cleanup[Job, Int, 1], False
    ]
    var first_child: Optional[ScopedFiber[ChildOp, origin_of(scope)]]
    var second_child: Optional[ScopedFiber[ChildOp, origin_of(scope)]]
    try:
        first_child = launch(0, env, scope, context)
        second_child = launch(1, env, scope, context)
    except:
        raise Error("shared provider child failed")
    var first = first_child.take()
    var second = second_child.take()
    var rejected = False
    try:
        _ = launch(0, env, scope, context)
    except reason:
        rejected = classify[Policy](reason^, Policy()) == 101
    var deadline = monotonic() + 5_000_000_000
    while (
        env.gates[0]._unsafe_mut_pointer()[].started.load() == 0
        or env.gates[1]._unsafe_mut_pointer()[].started.load() == 0
    ) and monotonic() < deadline:
        sleep(0.000001)
    var overlap = (
        env.gates[0]._unsafe_mut_pointer()[].started.load() == 1
        and env.gates[1]._unsafe_mut_pointer()[].started.load() == 1
    )
    first.request_interrupt()
    _ = first.join()
    var second_lane_claimed = env.tasks.is_busy()
    var second_pending = not second.poll()
    second.request_interrupt()
    _ = second.join()
    var report = ScopeFinalization[Int](PrimaryOutcome[Int].succeeded())
    while not scope.poll_close(report, context):
        sleep(0.000001)
    assert_true(overlap)
    assert_true(rejected)
    assert_true(second_pending)
    assert_true(second_lane_claimed)
    assert_equal(env.factories, 2)
    assert_equal(env.tasks.submitted(), 2)
    assert_equal(env.gates[0]._unsafe_mut_pointer()[].released.load(), 1)
    assert_equal(env.gates[1]._unsafe_mut_pointer()[].released.load(), 1)
    assert_true(not env.tasks.is_busy())
    print(
        "one width-two provider admits two overlapping scoped forks, refuses"
        " third before factory, and joins lanes independently: PASS"
    )


def main() raises:
    var memory = PreparedMemory(8, 4096)
    exercise(memory)
    exercise[True](memory)
    assert_equal(memory.usage().active, 0)
    print(
        "MAX scoped fiber interrupt waits for release and retires admitted"
        " records: PASS"
    )
    var dynamic_memory = PreparedMemory(32, 4096)
    exercise_dynamic(dynamic_memory)
    exercise_dynamic[True](dynamic_memory)
    exercise_dynamic[closed=True](dynamic_memory)
    exercise_dynamic[parent_cancel=True](dynamic_memory)
    exercise_child_close(dynamic_memory)
    exercise_parent_cancellation(dynamic_memory)
    exercise_parent_cancellation[True](dynamic_memory)
    exercise_shared_provider(dynamic_memory)
    assert_equal(dynamic_memory.usage().active, 0)
    print(
        "dynamic scope child admission, group interruption, and MAX settlement"
        " before release: PASS"
    )
