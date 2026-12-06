"""Typed projections admitted before a journal mutation commits."""
from ...memory.storage import PreparedMemory, MemoryError
from ..types import WorkflowStoredValue, StoredWorkflowHead as WorkflowHead
from ..history import (
    StoredWorkflowSnapshot as WorkflowSnapshot,
    _snapshot_sequence,
)
from .state import _Run


def head[
    K: WorkflowStoredValue, B: WorkflowStoredValue, history: Int
](
    unused: NoneType,
    record: _Run[K, B, history],
    var header: WorkflowHead[K, B],
) raises MemoryError -> WorkflowHead[K, B]:
    return header^


def snapshot[
    K: WorkflowStoredValue, B: WorkflowStoredValue, history: Int
](
    memory: PreparedMemory,
    record: _Run[K, B, history],
    var header: WorkflowHead[K, B],
) raises MemoryError -> WorkflowSnapshot[K, B]:
    # The supplied header owns the prospective state. Histories are the actual
    # resident histories, retained under the same engine gate before mutation.
    var activities = _snapshot_sequence(record.activities, memory)
    var children = _snapshot_sequence(record.children, memory)
    var signals = _snapshot_sequence(record.signals, memory)
    var compensations = _snapshot_sequence(record.compensations, memory)
    var races = _snapshot_sequence(record.races, memory)
    return WorkflowSnapshot[K, B](
        header^, activities^, children^, signals^, compensations^, races^
    )


def require_completed_descendants[
    K: WorkflowStoredValue, B: WorkflowStoredValue, D: Int, R: Int, H: Int
](state: _State[K, B, D, R, H], run: K) raises WorkflowError:
    """Traverse the existing bounded ownership graph while its gate is held."""
    var root = _find(state, run)
    if root < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    var selected = Array[Bool, R](fill=False)
    var pending = Array[Int, R](fill=-1)
    selected[root] = True
    pending[0] = root
    var head = 0
    var tail = 1
    while head < tail:
        var index = pending[head]
        head += 1
        ref row = state.run_table[index].value()
        for offset in range(H):
            if case .some(ref child) = row.children[offset]:
                var target = _find(state, child.handle.run)
                if target < 0:
                    raise WorkflowError(WorkflowError.StateConflict)
                if selected[target]:
                    raise WorkflowError(WorkflowError.ChildConflict)
                var status = state.run_table[target].value().status
                if (
                    status != WorkflowStatus.Completed
                    and status != WorkflowStatus.Cancelled
                ):
                    raise WorkflowError(WorkflowError.StateConflict)
                selected[target] = True
                pending[tail] = target
                tail += 1


from .state import _State
from .children import _find
from ..types import WorkflowError, StoredWorkflowStatus as WorkflowStatus
