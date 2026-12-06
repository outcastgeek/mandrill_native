from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from std.reflection import reflect
from effect.core.outcome import FailureReason, classify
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
)
from effect.core.computation import HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.runtime.async_run import start_effect
from effect.runtime.poll import RunContext
from effect.runtime.parallel import (
    ParallelJob,
    CancellationView,
    TaskStatus,
    ParallelReport,
)
from effect.runtime.max_cpu import (
    MAXCPUProvider,
    HasMAXCPUProvider,
    MAXParallelOperation,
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
struct Job(ParallelJob):
    var gate: SharedSlot[Gate]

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
        return .interrupted


struct Policy(Copyable, FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return 90 + reason.code

    def interruption(self) -> Int:
        return 91

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return 100 + reason.code

    def defect(self, var reason: Defect) -> Int:
        return 200 + reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return 300


def on_memory(error: MemoryError) -> Int:
    return 90


def on_cancel() -> Int:
    return 91


def on_loss() -> Int:
    return 92


def prepare(input: Int, mut env: Env) -> Outcome[SlotLease[Array[Job, 2]], Int]:
    return prepare_from(env.memory(), env.gate)


def prepare_from(
    backing: PreparedMemory,
    gate: SharedSlot[Gate],
) -> Outcome[SlotLease[Array[Job, 2]], Int]:
    _ = gate._unsafe_mut_pointer()[].factories.fetch_add(1)
    try:
        var reserved = backing.reserve[Array[Job, 2]]()
        var jobs: Array[Job, 2] = [
            Job(gate.try_clone()),
            Job(gate.try_clone()),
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


def expect_failure(
    var result: Optional[Outcome[Int, Int]], expected: Int
) raises:
    if case .some(var value) = result^:
        assert_true(value.is_failure())
        try:
            _ = value^.take()
        except error:
            assert_equal(error, expected)
    else:
        raise Error("missing outcome")


def expect_failure(
    var result: Optional[Outcome[Int, FailureReason[Int]]], expected: Int
) raises:
    if case .some(var value) = result^:
        assert_true(value.is_failure())
        try:
            _ = value^.take()
        except reason:
            assert_equal(classify[Policy](reason^, Policy()), expected)
    else:
        raise Error("missing raw outcome")


def make_env(
    memory: PreparedMemory, gate: SharedSlot[Gate], budget: Int = -1
) raises -> Env:
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    return Env(
        memory.try_clone(),
        MAXCPUProvider[2](contexts^, memory, budget),
        gate.try_clone(),
    )


def exercise(memory: PreparedMemory) raises:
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
    var env = make_env(memory, gate)
    comptime Op = MAXParallelOperation[
        Job, Int, Policy, 2, 2, finish, empty_cleanup[Job, Int, 2]
    ]
    var first = Op(Policy())
    var prepared = prepare(0, env)
    first.start(env.cpu_provider(), prepared^.take(), memory)
    var signals = gate._unsafe_mut_pointer()
    var context = RunContext()
    var deadline = monotonic() + 5_000_000_000
    while signals[].entered.load() != 2 and monotonic() < deadline:
        sleep(0.000001)
    var both_entered = signals[].entered.load() == 2
    var busy_before = env.tasks.is_busy()
    var restart = prepare(0, env)
    var restart_refused = False
    var restart_jobs = restart^.take()
    try:
        first.start(env.cpu_provider(), restart_jobs^, memory)
    except error:
        restart_refused = error.code == MemoryError.InvalidLayout
    var second = Op(Policy())
    var another = prepare(0, env)
    second.start(env.cpu_provider(), another^.take(), memory)
    var second_result = second.poll(context)
    var submissions = env.tasks.submitted()
    var busy_after = env.tasks.is_busy()
    context.request_cancel()
    var first_pending = not first.poll(context)
    deadline = monotonic() + 5_000_000_000
    while signals[].releasing.load() != 2 and monotonic() < deadline:
        sleep(0.000001)
    var both_releasing = signals[].releasing.load() == 2
    var cleanup_pending = not first.poll(context)
    signals[].release.store(1)
    env.tasks.synchronize()
    var result = first.poll(context)
    if not second_result:
        second_result = second.poll(context)
    expect_failure(second_result^, 101)
    expect_failure(result^, 91)
    assert_true(both_entered)
    assert_true(both_releasing)
    assert_true(restart_refused)
    assert_true(busy_before)
    assert_true(busy_after)
    assert_equal(submissions, 2)
    assert_true(first_pending)
    assert_true(cleanup_pending)
    assert_false(env.tasks.is_busy())
    print(
        "MAX reentrant group refuses without disturbing accepted work;"
        " cancellation settles before release: PASS"
    )


def partial(memory: PreparedMemory) raises:
    var reserved = memory.reserve[Gate]()
    var gate = (
        reserved
        ^.initialize(
            Gate(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(1)),
            )
        ).share()
    )
    var env = make_env(memory, gate, 1)
    comptime Op = MAXParallelOperation[
        Job, Int, Policy, 2, 2, finish, empty_cleanup[Job, Int, 2]
    ]
    var operation = Op(Policy())
    var prepared = prepare(0, env)
    operation.start(env.cpu_provider(), prepared^.take(), memory)
    var context = RunContext()
    env.tasks.synchronize()
    var result = operation.poll(context)
    expect_failure(result^, 101)
    assert_equal(env.tasks.submitted(), 1)
    assert_false(env.tasks.is_busy())
    print(
        "MAX second submission refusal cancels and settles first accepted"
        " callback: PASS"
    )


@fieldwise_init
struct DomainJob(ParallelJob, UnsafeAuditedCapture):
    var output: Optional[Outcome[Int, Int]]

    @staticmethod
    def audit_capture():
        # This concrete opaque Optional/Outcome contains only owned Int arms.
        comptime fields = reflect[Self].field_types()
        comptime assert (
            reflect[Self].field_count() == 1
        ), "fixture ownership shape changed; review audit"
        comptime assert (
            fields[0] == Optional[Outcome[Int, Int]]
        ), "fixture ownership shape changed; review audit"
        require_owned_capture[Int]()

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        self.output = Outcome[Int, Int].failure(77)
        return .job_failed


def collect(
    var jobs: SlotLease[Array[DomainJob, 2]], status: ParallelReport
) -> Outcome[Int, Int]:
    for i in range(2):
        if jobs.value()[i].output:
            return jobs.value()[i].output.take()
    return Outcome[Int, Int].failure(999)


def domain(memory: PreparedMemory) raises:
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var provider = MAXCPUProvider[2](contexts^, memory)
    var reserved = memory.reserve[Array[DomainJob, 2]]()
    var jobs: Array[DomainJob, 2] = [DomainJob(None), DomainJob(None)]
    var operation = MAXParallelOperation[
        DomainJob, Int, Policy, 2, 2, collect, empty_cleanup[DomainJob, Int, 2]
    ](Policy())
    operation.start(provider, reserved^.initialize(jobs^), memory)
    var context = RunContext()
    provider.synchronize()
    var result = operation.poll(context)
    expect_failure(result^, 77)
    print(
        "MAX domain E payload is preserved separately from provider rejection:"
        " PASS"
    )


def aliased_contexts(memory: PreparedMemory) raises:
    var reserved = memory.reserve[Gate]()
    var gate = (
        reserved
        ^.initialize(
            Gate(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(1)),
            )
        ).share()
    )
    var context = DeviceContext.CPU(api="cpu")
    var contexts: Array[DeviceContext.CPU, 2] = [context, context]
    var env = Env(
        memory.try_clone(),
        MAXCPUProvider[2](contexts^, memory),
        gate.try_clone(),
    )
    var construction = PreparedMemory(8, 2048)
    var recipe = parallel_pending_effect[
        Int,
        Job,
        Int,
        Policy,
        Env,
        2,
        prepare,
        finish,
        empty_cleanup[Job, Int, 2],
        on_memory,
    ](0, Policy(), construction)
    var admitted = start_effect(Policy(), recipe^, env^)
    var (driver, observer) = admitted^.take()
    assert_true(driver.poll())
    expect_failure(observer.poll(), 101)
    assert_equal(gate._unsafe_mut_pointer()[].factories.load(), 0)
    assert_equal(gate._unsafe_mut_pointer()[].entered.load(), 0)
    print("MAX aliased context handles refuse before factory/enqueue: PASS")


def prepare_detached(
    backing: PreparedMemory,
    mut env: Env,
) -> Outcome[SlotLease[Array[Job, 2]], Int]:
    return prepare_from(backing, env.gate)


def prepare_rebound(
    backing: PreparedMemory,
    mut env: Env,
) -> Outcome[SlotLease[Array[Job, 2]], Int]:
    try:
        env.storage = backing.try_clone()
    except error:
        return Outcome[SlotLease[Array[Job, 2]], Int].failure(on_memory(error))
    return prepare(0, env)


def backing_contract(memory: PreparedMemory) raises:
    comptime wrong_backing = 90 + MemoryError.InvalidLayout
    var other = PreparedMemory(16, 4096)
    var slot = memory.reserve[Gate]()
    var gate = (
        slot
        ^.initialize(
            Gate(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(1)),
            )
        ).share()
    )
    var env = make_env(memory, gate)
    var construction = PreparedMemory(8, 2048)
    var wrong_jobs = parallel_pending_effect[
        PreparedMemory,
        Job,
        Int,
        Policy,
        Env,
        2,
        prepare_detached,
        finish,
        empty_cleanup[Job, Int, 2],
        on_memory,
    ](other.try_clone(), Policy(), construction)
    expect_failure(Optional(wrong_jobs.run(env, Policy())), wrong_backing)
    assert_equal(gate._unsafe_mut_pointer()[].factories.load(), 1)
    assert_equal(other.usage().active, 0)

    var changed_r = parallel_pending_effect[
        PreparedMemory,
        Job,
        Int,
        Policy,
        Env,
        2,
        prepare_rebound,
        finish,
        empty_cleanup[Job, Int, 2],
        on_memory,
    ](other.try_clone(), Policy(), construction)
    expect_failure(Optional(changed_r.run(env, Policy())), wrong_backing)
    assert_equal(gate._unsafe_mut_pointer()[].factories.load(), 2)
    assert_equal(other.usage().active, 0)

    var wrong_provider = parallel_pending_effect[
        Int,
        Job,
        Int,
        Policy,
        Env,
        2,
        prepare,
        finish,
        empty_cleanup[Job, Int, 2],
        on_memory,
    ](0, Policy(), construction)
    expect_failure(Optional(wrong_provider.run(env, Policy())), wrong_backing)
    assert_equal(gate._unsafe_mut_pointer()[].factories.load(), 2)
    assert_equal(gate._unsafe_mut_pointer()[].entered.load(), 0)
    assert_equal(env.tasks.submitted(), 0)
    assert_equal(other.usage().active, 0)
    print(
        "MAX foreign provider, job storage, and changed R refuse without native"
        " submission: PASS"
    )


def main() raises:
    var memory = PreparedMemory(32, 4096)
    if parallelism_level() <= 2:
        print(
            "MAX low-thread capacity refusal covered by max_pending_effect;"
            " independent contract cases require 3 runtime slots"
        )
        return
    aliased_contexts(memory)
    assert_equal(memory.usage().active, 0)
    backing_contract(memory)
    assert_equal(memory.usage().active, 0)
    exercise(memory)
    assert_equal(memory.usage().active, 0)
    partial(memory)
    assert_equal(memory.usage().active, 0)
    domain(memory)
    assert_equal(memory.usage().active, 0)
