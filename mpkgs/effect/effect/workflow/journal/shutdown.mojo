"""Atomic process-local shutdown; the caller holds the journal state gate."""
from .state import _State
from ..types import StoredWorkflowStatus as WorkflowStatus
from ...core.encoded import EncodedValue


struct WorkflowShutdownPolicy(ImplicitlyCopyable):
    var _force: Bool

    def __init__(out self, *, unsafe_force: Bool):
        self._force = unsafe_force

    @staticmethod
    def preserve_for_recovery() -> Self:
        return Self(unsafe_force=False)

    @staticmethod
    def force_interrupt() -> Self:
        return Self(unsafe_force=True)


@fieldwise_init
struct WorkflowShutdownReport(ImplicitlyCopyable):
    var already_shutdown: Bool
    var abandoned: UInt
    var interrupted: UInt


def shutdown[
    K: EncodedValue, B: EncodedValue, D: Int, N: Int, H: Int
](
    mut state: _State[K, B, D, N, H], policy: WorkflowShutdownPolicy
) -> WorkflowShutdownReport:
    if state.closed:
        return WorkflowShutdownReport(True, 0, 0)
    state.closed = True
    var abandoned = UInt(0)
    var interrupted = UInt(0)
    for index in range(N):
        if state.run_table[index]:
            ref row = state.run_table[index].value()
            if policy._force:
                if (
                    row.status != WorkflowStatus.Completed
                    and row.status != WorkflowStatus.Cancelled
                ):
                    row.status = WorkflowStatus.Cancelled
                    row.deadline = None
                    row.waiting_on = None
                    interrupted += 1
            elif row.status == WorkflowStatus.Running:
                row.status = WorkflowStatus.Abandoned
                abandoned += 1
    # Snapshot payloads, histories, wake reasons, revisions and executions
    # retain their original R owners. This scalar report requires no storage.
    return WorkflowShutdownReport(False, abandoned, interrupted)
