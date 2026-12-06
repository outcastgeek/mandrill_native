"""Public task recipe construction requires its explicit R capability."""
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
    HasMAXTaskProvider,
    task_pending_effect,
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


struct Operation(PendingOperation):
    comptime A = Int
    comptime E = Int

    def __init__(out self):
        pass

    def poll(mut self, mut context: RunContext) -> Optional[Outcome[Int, Int]]:
        return Outcome[Int, Int].success(1)

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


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
) -> Outcome[SlotLease[Array[DriverJob[Operation], 1]], Int]:
    return Outcome[SlotLease[Array[DriverJob[Operation], 1]], Int].failure(1)


def finish(
    var jobs: SlotLease[Array[DriverJob[Operation], 1]], report: ParallelReport
) -> Outcome[Int, Int]:
    return Outcome[Int, Int].success(1)


def main() raises:
    var construction = PreparedMemory(4, 1024)
    # expected-error: parameter 'R' has 'HasMemory & HasMAXTaskProvider' type
    var recipe = task_pending_effect[
        Int,
        Operation,
        Int,
        Policy,
        Environment,
        1,
        make_jobs,
        finish,
        empty_cleanup[DriverJob[Operation], Int, 1],
        on_memory,
    ](0, Policy(), construction)
    _ = recipe^
