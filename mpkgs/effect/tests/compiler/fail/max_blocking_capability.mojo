"""Public blocking recipe construction requires its explicit R capability."""
from effect.memory.storage import PreparedMemory, MemoryError, SlotLease
from effect.core.computation import HasMemory
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.runtime.max_cpu import (
    MAXCPUProvider,
    HasMAXBlockingProvider,
    blocking_pending_effect,
    empty_cleanup,
)
from effect.runtime.parallel import (
    ParallelJob,
    CancellationView,
    TaskStatus,
    ParallelReport,
    DriverJob,
)
from effect.runtime.poll import PendingOperation, RunContext


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


struct Job(ParallelJob):
    def __init__(out self):
        pass

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        return .success


struct Policy(Copyable, FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var error: Refusal) -> Int:
        return error.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, error: ProviderFailure) -> Int:
        return error.code

    def defect(self, var error: Defect) -> Int:
        return error.code

    def finalization(self, var error: Finalization[Int]) -> Int:
        return -2


def on_memory(error: MemoryError) -> Int:
    return error.code


def make_jobs(
    input: Int, mut env: Environment
) -> Outcome[SlotLease[Array[Job, 1]], Int]:
    return Outcome[SlotLease[Array[Job, 1]], Int].failure(1)


def finish(
    var jobs: SlotLease[Array[Job, 1]], report: ParallelReport
) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(1)


def main() raises:
    var construction = PreparedMemory(4, 1024)
    # expected-error: parameter 'R' has 'HasMemory & HasMAXBlockingProvider' type
    var recipe = blocking_pending_effect[
        Int,
        Job,
        Int,
        Policy,
        Environment,
        1,
        make_jobs,
        finish,
        empty_cleanup[Job, Int, 1],
        on_memory,
    ](0, Policy(), construction)
    _ = recipe^
