"""Child journal transactions; the caller holds the shared state gate."""
from .state import _State
from .child_values import ChildWait, ChildTerminal
from ..types import (
    StoredRecordedChild as RecordedChild,
    WorkflowError,
    StoredWorkflowStatus as WorkflowStatus,
    StoredWorkflowWait as WorkflowWait,
    StoredWorkflowWakeReason as WorkflowWakeReason,
    CancellationOutcome,
)
from ...core.encoded import EncodedValue
from ...memory.storage import MemoryError


def _find[
    K: EncodedValue, B: EncodedValue, D: Int, R: Int, H: Int
](state: _State[K, B, D, R, H], key: K) -> Int:
    for index in range(R):
        if case .some(ref row) = state.run_table[index]:
            if row.handle.run.equals(key):
                return index
    return -1


def _terminal(status: Int) -> Bool:
    return (
        status == WorkflowStatus.Completed
        or status == WorkflowStatus.Cancelled
        or status == WorkflowStatus.Abandoned
    )


def link[
    K: EncodedValue, B: EncodedValue, D: Int, R: Int, H: Int
](
    mut state: _State[K, B, D, R, H], parent: K, child: RecordedChild[K, B]
) raises WorkflowError -> RecordedChild[K, B]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    if parent.equals(child.handle.run):
        raise WorkflowError(WorkflowError.ChildConflict)
    var started = _find(state, child.handle.run)
    if started >= 0:
        ref row = state.run_table[started].value()
        if not row.handle.equals(child.handle) or not row.input.equals(
            child.encoded_input
        ):
            raise WorkflowError(WorkflowError.ChildConflict)
    var owner = _find(state, parent)
    if owner < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    var vacant = -1
    for offset in range(H):
        ref slot = state.run_table[owner].value().children[offset]
        if case .some(ref prior) = slot:
            if prior.handle.run.equals(child.handle.run):
                if not prior.equals(child):
                    raise WorkflowError(WorkflowError.ChildConflict)
                try:
                    return prior.try_clone()
                except error:
                    raise WorkflowError.from_memory(error)
        elif vacant < 0:
            vacant = offset
    if _terminal(state.run_table[owner].value().status):
        raise WorkflowError(WorkflowError.TerminalRun)
    # Build the existing parent ownership graph without retaining extra keys.
    var parents = Array[Int, R](fill=-1)
    for index in range(R):
        if case .some(ref row) = state.run_table[index]:
            for offset in range(H):
                if case .some(ref linked) = row.children[offset]:
                    if index != owner and linked.handle.run.equals(
                        child.handle.run
                    ):
                        raise WorkflowError(WorkflowError.ChildConflict)
                    var target = _find(state, linked.handle.run)
                    if target >= 0:
                        parents[target] = index
    var ancestor = owner
    var remaining = R
    while ancestor >= 0:
        if remaining == 0 or state.run_table[
            ancestor
        ].value().handle.run.equals(child.handle.run):
            raise WorkflowError(WorkflowError.ChildConflict)
        remaining -= 1
        ancestor = parents[ancestor]
    if vacant < 0:
        raise WorkflowError.from_memory(MemoryError(MemoryError.NoSlot))
    var length = child.encoded_input.byte_length()
    if (
        child.handle.run.byte_length() > state.identity_limit
        or child.handle.definition.byte_length() > state.identity_limit
        or length > state.payload_limit
    ):
        raise WorkflowError.from_memory(MemoryError(MemoryError.ValueTooLarge))
    ref row = state.run_table[owner].value()
    if (
        length > state.run_limit
        or row.retained_bytes > state.run_limit - length
    ):
        raise WorkflowError.from_memory(MemoryError(MemoryError.ValueTooLarge))
    if row.revision == UInt64.max:
        raise WorkflowError.from_memory(
            MemoryError(MemoryError.ArithmeticOverflow)
        )
    try:
        var installed = child.try_clone()
        var output = child.try_clone()
        row.children[vacant] = installed^
        row.retained_bytes += length
        row.revision += 1
        return output^
    except error:
        raise WorkflowError.from_memory(error)


def wait[
    K: EncodedValue, B: EncodedValue, D: Int, R: Int, H: Int
](
    mut state: _State[K, B, D, R, H], parent: K, child: K
) raises WorkflowError -> ChildWait[ChildTerminal[B]]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    var owner = _find(state, parent)
    if owner < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    var linked = False
    for offset in range(H):
        ref slot = state.run_table[owner].value().children[offset]
        if case .some(ref entry) = slot:
            if entry.handle.run.equals(child):
                linked = True
    if not linked:
        raise WorkflowError(WorkflowError.ChildConflict)
    if _terminal(state.run_table[owner].value().status):
        raise WorkflowError(WorkflowError.TerminalRun)
    var target = _find(state, child)
    if (
        target >= 0
        and state.run_table[target].value().status == WorkflowStatus.Completed
        and not state.run_table[target].value().outcome
    ):
        raise WorkflowError(WorkflowError.InvalidTransition)
    try:
        if target >= 0 and _terminal(state.run_table[target].value().status):
            ref row = state.run_table[target].value()
            var terminal = ChildTerminal[B].abandoned()
            if row.status == WorkflowStatus.Completed:
                terminal = ChildTerminal[B].completed(
                    row.outcome.value().try_clone()
                )
            elif row.status == WorkflowStatus.Cancelled:
                terminal = ChildTerminal[B].cancelled()
            var wake = WorkflowWakeReason[K](
                WorkflowWakeReason[K].Child, child.try_clone(), 0, 0
            )
            ref parent_row = state.run_table[owner].value()
            parent_row.waiting_on = None
            parent_row.wake_reason = wake^
            if parent_row.status == WorkflowStatus.Suspended:
                parent_row.status = WorkflowStatus.Ready
            return ChildWait[ChildTerminal[B]].terminal(terminal^)
        var waiting = WorkflowWait[K](
            WorkflowWait[K].Child, child.try_clone(), 0, 0
        )
        ref parent_row = state.run_table[owner].value()
        parent_row.status = WorkflowStatus.Suspended
        parent_row.waiting_on = waiting^
        parent_row.wake_reason = None
        return ChildWait[ChildTerminal[B]].waiting()
    except error:
        raise WorkflowError.from_memory(error)


def prepare_parent_wake[
    K: EncodedValue, B: EncodedValue, D: Int, R: Int, H: Int
](state: _State[K, B, D, R, H], child: K) raises MemoryError -> Array[
    Optional[K], R
]:
    var wakes = Array[Optional[K], R]()
    for index in range(R):
        if case .some(ref row) = state.run_table[index]:
            if row.status == WorkflowStatus.Suspended and row.waiting_on:
                ref waiting = row.waiting_on.value()
                if waiting.kind == WorkflowWait[
                    K
                ].Child and waiting.identity.equals(child):
                    wakes[index] = child.try_clone()
    return wakes^


def install_parent_wake[
    K: EncodedValue, B: EncodedValue, D: Int, R: Int, H: Int
](mut state: _State[K, B, D, R, H], var wakes: Array[Optional[K], R]):
    for index in range(R):
        if wakes[index]:
            ref row = state.run_table[index].value()
            row.status = WorkflowStatus.Ready
            row.waiting_on = None
            row.wake_reason = WorkflowWakeReason[K](
                WorkflowWakeReason[K].Child, wakes[index].take(), 0, 0
            )


def cancel[
    K: EncodedValue, B: EncodedValue, D: Int, R: Int, H: Int
](
    mut state: _State[K, B, D, R, H], run: K, force: Bool = False
) raises WorkflowError -> Int:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    var root = _find(state, run)
    if root < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    var selected = Array[Bool, R](fill=False)
    selected[root] = True
    # Traverse each resident descendant once using the actual run inventory.
    var pending = Array[Int, R](fill=-1)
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
                if target >= 0:
                    if selected[target]:
                        raise WorkflowError(WorkflowError.ChildConflict)
                    selected[target] = True
                    pending[tail] = target
                    tail += 1
    if not force:
        for index in range(R):
            if (
                selected[index]
                and state.run_table[index].value().status
                == WorkflowStatus.Running
            ):
                return CancellationOutcome.Active
    var status = state.run_table[root].value().status
    if status == WorkflowStatus.Completed:
        return CancellationOutcome.AlreadyCompleted
    if status == WorkflowStatus.Cancelled:
        return CancellationOutcome.AlreadyCancelled
    var wakes: Array[Optional[K], R]
    try:
        wakes = prepare_parent_wake(state, run)
    except error:
        raise WorkflowError.from_memory(error)
    for index in range(R):
        if selected[index]:
            ref row = state.run_table[index].value()
            if row.status != WorkflowStatus.Completed:
                row.status = WorkflowStatus.Cancelled
                row.deadline = None
                row.waiting_on = None
                row.wake_reason = None
    install_parent_wake(state, wakes^)
    return CancellationOutcome.Cancelled
