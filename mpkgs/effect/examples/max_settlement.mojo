"""Finite checksum batches: cancel, join, reuse, refuse, and close selected MAX lanes."""

from max.gpu.host import DeviceContext
from std.time import sleep
from effect.core.computation import HasMemory
from effect.core.outcome import (
    CleanupCustody,
    Defect,
    FailurePolicy,
    Finalization,
    Outcome,
    ProviderFailure,
    Refusal,
)
from effect.memory.storage import PreparedMemory, SlotLease
from effect.runtime.max_cpu import (
    HasMAXCPUProvider,
    MAXCPUProvider,
    MAXParallelOperation,
)
from effect.runtime.parallel import (
    CancellationView,
    ParallelJob,
    ParallelReport,
    TaskStatus,
)
from effect.runtime.poll import RunContext


@fieldwise_init
struct WorkError(ImplicitlyCopyable):
    var category: Int
    var detail: Int


struct Errors(Copyable, FailurePolicy):
    comptime E = WorkError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> WorkError:
        return WorkError(1, reason.code)

    def interruption(self) -> WorkError:
        return WorkError(2, 0)

    def provider_failure(self, reason: ProviderFailure) -> WorkError:
        return WorkError(3, reason.code)

    def defect(self, var reason: Defect) -> WorkError:
        return WorkError(4, reason.code)

    def finalization(self, var reason: Finalization[WorkError]) -> WorkError:
        return WorkError(5, reason.cleanups.count())


comptime Payload = Array[Int, 8]


@fieldwise_init
struct ChecksumJob(ParallelJob):
    var payload: Optional[SlotLease[Payload]]
    var checksum: Int

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        guard case .some(ref payload) = self.payload else:
            return .job_failed
        for value in payload.value():
            if cancellation.is_requested():
                return .interrupted
            self.checksum += value
        return .success


@fieldwise_init
struct Environment(HasMAXCPUProvider, HasMemory):
    comptime cpu_width = 2
    var storage: PreparedMemory
    var provider: MAXCPUProvider[2]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def cpu_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.provider


def prepare(env: Environment) raises -> SlotLease[Array[ChecksumJob, 2]]:
    var batch = env.memory().reserve[Array[ChecksumJob, 2]]()
    var first = env.memory().reserve[Payload]()
    var second = env.memory().reserve[Payload]()
    var first_bytes: Payload = [1, 2, 3, 4, 5, 6, 7, 8]
    var second_bytes: Payload = [8, 7, 6, 5, 4, 3, 2, 1]
    var jobs: Array[ChecksumJob, 2] = [
        ChecksumJob(first^.initialize(first_bytes^), 0),
        ChecksumJob(second^.initialize(second_bytes^), 0),
    ]
    return batch^.initialize(jobs^)


def finish(
    var jobs: SlotLease[Array[ChecksumJob, 2]], report: ParallelReport
) -> Outcome[Int, WorkError]:
    return Outcome[Int, WorkError].success(
        jobs.value()[0].checksum + jobs.value()[1].checksum
    )


def release_payloads(
    mut jobs: SlotLease[Array[ChecksumJob, 2]], report: ParallelReport
) -> CleanupCustody[WorkError]:
    # The adapter calls cleanup only after every accepted callback has joined.
    for i in range(2):
        if jobs.value()[i].payload:
            _ = jobs.value()[i].payload.take()
    print("joined callbacks:", report.accepted, "; released batch payloads")
    return CleanupCustody[WorkError]()


comptime Batch = MAXParallelOperation[
    ChecksumJob, Int, Errors, 2, 2, finish, release_payloads
]


def join(mut operation: Batch) -> Outcome[Int, WorkError]:
    var context = RunContext()
    var result = operation.poll(context)
    while not result:
        sleep(0.000001)
        result = operation.poll(context)
    return operation.classify(result.take())


def display(label: String, var result: Outcome[Int, WorkError]):
    try:
        print(label, "checksum:", result^.take())
    except error:
        print(label, "error category:", error.category, "detail:", error.detail)


def run_batch(mut env: Environment, cancel: Bool):
    try:
        var jobs = prepare(env)
        var operation = Batch(Errors())
        # Keep the memory borrow separate from the mutable provider projection.
        var memory = env.memory().try_clone()
        operation.start(env.cpu_provider(), jobs^, memory)
        if cancel:
            operation.request_interrupt()
        display("batch", join(operation))
    except error:
        print("batch preparation refused:", error)


def make_environment(
    memory: PreparedMemory, budget: Int = -1
) raises -> Environment:
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    return Environment(
        memory.try_clone(), MAXCPUProvider[2](contexts^, memory, budget)
    )


def main() raises:
    var memory = PreparedMemory(24, 4096)
    var env = make_environment(memory)
    run_batch(env, True)
    # Join releases admission, allowing the same selected provider to be reused.
    run_batch(env, False)
    env.cpu_provider().close()
    run_batch(env, False)

    # A configured submission limit can refuse the second lane after accepting
    # the first. Joining retains accepted jobs and payloads through cancellation.
    var limited = make_environment(memory, 1)
    run_batch(limited, False)
    limited.cpu_provider().close()
