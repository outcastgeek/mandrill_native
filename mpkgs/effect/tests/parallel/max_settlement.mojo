"""Effect-owned callback custody through normal MAX settlement transitions."""
from max.gpu.host import DeviceContext
from std.atomic import Atomic
from std.runtime import parallelism_level
from std.testing import assert_equal, assert_false, assert_true
from std.time import monotonic, sleep
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory, SharedSlot, SlotLease
from effect.runtime.max_cpu import (
    MAXCPUProvider,
    MAXParallelOperation,
    empty_cleanup,
)
from effect.runtime.parallel import (
    ParallelJob,
    CancellationView,
    ParallelReport,
    TaskStatus,
)
from effect.runtime.poll import RunContext
from max_contracts import (
    Gate,
    Job,
    Policy,
    prepare,
    finish,
    make_env,
    expect_failure,
    partial,
    domain,
)


@fieldwise_init
struct Owners(Movable):
    var executed: Atomic[Int64]
    var dropped: Atomic[Int64]


@fieldwise_init
struct SuccessJob(ParallelJob):
    var owners: SharedSlot[Owners]
    var result: Int

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        self.result = 21
        _ = self.owners._unsafe_mut_pointer()[].executed.fetch_add(1)
        return .success

    def __deinit__(deinit self):
        _ = self.owners._unsafe_mut_pointer()[].dropped.fetch_add(1)


def collect_success(
    var jobs: SlotLease[Array[SuccessJob, 2]],
    report: ParallelReport,
) -> Outcome[Int, Int]:
    if report.status != TaskStatus.success or report.accepted != 2:
        return Outcome[Int, Int].failure(999)
    return Outcome[Int, Int].success(
        jobs.value()[0].result + jobs.value()[1].result
    )


def success(memory: PreparedMemory, mut provider: MAXCPUProvider[2]) raises:
    var reservation = memory.reserve[Owners]()
    var owners = (
        reservation
        ^.initialize(Owners(Atomic(Int64(0)), Atomic(Int64(0)))).share()
    )
    var slot = memory.reserve[Array[SuccessJob, 2]]()
    var jobs: Array[SuccessJob, 2] = [
        SuccessJob(owners.try_clone(), 0),
        SuccessJob(owners.try_clone(), 0),
    ]
    var operation = MAXParallelOperation[
        SuccessJob,
        Int,
        Policy,
        2,
        2,
        collect_success,
        empty_cleanup[SuccessJob, Int, 2],
    ](Policy())
    var before = provider.submitted()
    operation.start(provider, slot^.initialize(jobs^), memory)
    # Native synchronization completes callbacks but cannot consume Effect's
    # owning job lease. Only terminal collection retires these two job owners.
    provider.synchronize()
    assert_equal(owners._unsafe_mut_pointer()[].executed.load(), 2)
    assert_equal(owners._unsafe_mut_pointer()[].dropped.load(), 0)
    assert_true(provider.is_busy())
    var context = RunContext()
    var result = operation.poll(context)
    guard case .some(var value) = result^ else:
        raise Error("missing joined success")
    var collected: Int
    try:
        collected = value^.take()
    except reason:
        raise Error("unexpected failure from joined success")
    assert_equal(collected, 42)
    assert_equal(owners._unsafe_mut_pointer()[].dropped.load(), 2)
    assert_equal(provider.submitted(), before + 2)
    assert_false(provider.is_busy())
    assert_false(Bool(operation.poll(context)))


def cancellation_and_reuse(memory: PreparedMemory) raises:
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
    var operation = MAXParallelOperation[
        Job,
        Int,
        Policy,
        2,
        2,
        finish,
        empty_cleanup[Job, Int, 2],
    ](Policy())
    var prepared = prepare(0, env)
    operation.start(env.cpu_provider(), prepared^.take(), memory)
    var signals = gate._unsafe_mut_pointer()
    var deadline = monotonic() + 5_000_000_000
    while signals[].entered.load() != 2 and monotonic() < deadline:
        sleep(0.000001)
    var both_entered = signals[].entered.load() == 2
    var context = RunContext()
    context.request_cancel()
    var cancellation_pending = not operation.poll(context)
    deadline = monotonic() + 5_000_000_000
    while signals[].releasing.load() != 2 and monotonic() < deadline:
        sleep(0.000001)
    var both_releasing = signals[].releasing.load() == 2
    var cleanup_pending = not operation.poll(context)
    var lanes_retained = env.tasks.is_busy()
    # Always release cooperative cleanup before any assertion can raise.
    signals[].release.store(1)
    env.tasks.synchronize()
    expect_failure(operation.poll(context), 91)
    assert_true(both_entered)
    assert_true(both_releasing)
    assert_true(cancellation_pending)
    assert_true(cleanup_pending)
    assert_true(lanes_retained)
    assert_false(env.tasks.is_busy())
    assert_false(Bool(operation.poll(context)))
    success(memory, env.cpu_provider())
    assert_equal(env.tasks.submitted(), 4)


def normal(memory: PreparedMemory) raises:
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var provider = MAXCPUProvider[2](contexts^, memory)
    success(memory, provider)


def main() raises:
    if parallelism_level() <= 2:
        print("MAX settlement cases require three runtime slots")
        return
    var memory = PreparedMemory(32, 4096)
    normal(memory)
    assert_equal(memory.usage().active, 0)
    domain(memory)
    assert_equal(memory.usage().active, 0)
    partial(memory)
    assert_equal(memory.usage().active, 0)
    cancellation_and_reuse(memory)
    assert_equal(memory.usage().active, 0)
    print(
        "MAX accepted ownership, typed failure, partial refusal, joined"
        " cancellation and lane reuse: PASS"
    )
