"""Workflow histories share algorithms across ordinary and prepared inventories."""
from .state import _State, _Run, check_identity
from ...core.encoded import EncodedValue
from ...memory.storage import PreparedMemory, MemoryError, _checked_add
from ...memory.buffer import PreparedValues
from ...cache.index import CacheList
from ..types import (
    WorkflowError,
    StoredWorkflowStatus as WorkflowStatus,
    StoredWorkflowWait as WorkflowWait,
    StoredWorkflowWakeReason as WorkflowWakeReason,
    StoredRecordedChild as RecordedChild,
    StoredRecordedCompensation as RecordedCompensation,
    CompensationState,
    EncodedWorkflowOutcome,
    StoredRecordedRace as RecordedRace,
    CancellationOutcome,
)
from ..journal.child_values import ChildWait, ChildTerminal


def find[K: EncodedValue, B: EncodedValue](state: _State[K, B], key: K) -> Int:
    for index in range(len(state.runs)):
        if state.runs.get(index).handle.run.equals(key):
            return index
    return -1


def row[
    K: EncodedValue, B: EncodedValue
](mut state: _State[K, B], index: Int) -> ref[state] _Run[K, B]:
    # This mutable state owns the initialized row; journal operations never
    # resize the outer run inventory while its gated row is borrowed.
    return Pointer[_Run[K, B], origin_of(state)](
        unsafe_from_address=Int(Pointer(to=state.runs.get(index)))
    )[]


def terminal(status: Int) -> Bool:
    return (
        status == WorkflowStatus.Completed
        or status == WorkflowStatus.Cancelled
        or status == WorkflowStatus.Abandoned
    )


def _collect_descendants[
    K: EncodedValue, B: EncodedValue
](state: _State[K, B], run: K, root: Int) raises MemoryError -> Tuple[
    CacheList[K], Bool
]:
    var entries: CacheList[K]
    if state.prepared:
        entries = CacheList[K].checkout(state.prepared.value().descendants)
    else:
        entries = CacheList[K](state.memory)
    var branch = root
    var visited = 0
    while True:
        if branch >= 0:
            ref record = state.runs.get(branch)
            for offset in range(len(record.children)):
                entries.append(
                    record.children.get(offset).handle.run.try_clone()
                )
        if visited == len(entries):
            return entries^, False
        var pending = entries.remove(len(entries) - 1)
        var next = pending.take()
        if next.equals(run):
            return entries^, True
        for index in range(visited):
            if entries.get(index).equals(next):
                return entries^, True
        branch = find(state, next)
        entries.push_reserved(next^)
        # Rotate the pending suffix right once within the same admitted row.
        var remaining = len(entries) - visited - 1
        for index in range(remaining):
            var moved = entries.remove(visited)
            entries.push_reserved(moved.take())
        visited += 1


def descendants[
    K: EncodedValue, B: EncodedValue
](state: _State[K, B], run: K) raises WorkflowError -> CacheList[K]:
    var root = find(state, run)
    if root < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    var staged: Tuple[CacheList[K], Bool]
    try:
        staged = _collect_descendants(state, run, root)
    except error:
        raise WorkflowError.from_memory(error)
    var entries, conflict = staged^
    if conflict:
        raise WorkflowError(WorkflowError.ChildConflict)
    return entries^


def prepare_parent_wake[
    K: EncodedValue, B: EncodedValue
](state: _State[K, B], child: K) raises MemoryError -> PreparedValues[
    Tuple[Int, K]
]:
    var count = 0
    for index in range(len(state.runs)):
        ref parent = state.runs.get(index)
        if parent.status == WorkflowStatus.Suspended and parent.waiting_on:
            ref waiting = parent.waiting_on.value()
            if waiting.kind == WorkflowWait[
                K
            ].Child and waiting.identity.equals(child):
                count += 1
    var output = PreparedValues[Tuple[Int, K]](state.memory, count)
    for index in range(len(state.runs)):
        ref parent = state.runs.get(index)
        if parent.status == WorkflowStatus.Suspended and parent.waiting_on:
            ref waiting = parent.waiting_on.value()
            if waiting.kind == WorkflowWait[
                K
            ].Child and waiting.identity.equals(child):
                output.append((index, child.try_clone()))
    return output^


def install_parent_wake[
    K: EncodedValue, B: EncodedValue
](mut state: _State[K, B], var wakes: PreparedValues[Tuple[Int, K]]):
    while len(wakes) > 0:
        var next = wakes.pop()
        var index, identity = next.take()
        ref parent = row(state, index)
        parent.status = WorkflowStatus.Ready
        parent.waiting_on = None
        parent.wake_reason = WorkflowWakeReason[K](
            WorkflowWakeReason[K].Child, identity^, 0, 0
        )


def link_child[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B], parent: K, child: RecordedChild[K, B]
) raises WorkflowError -> RecordedChild[K, B]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    if parent.equals(child.handle.run):
        raise WorkflowError(WorkflowError.ChildConflict)
    var started = find(state, child.handle.run)
    if started >= 0:
        ref existing = state.runs.get(started)
        if not existing.handle.equals(
            child.handle
        ) or not existing.input.equals(child.encoded_input):
            raise WorkflowError(WorkflowError.ChildConflict)
    var owner = find(state, parent)
    if owner < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    for offset in range(len(state.runs.get(owner).children)):
        ref prior = state.runs.get(owner).children.get(offset)
        if prior.handle.run.equals(child.handle.run):
            if not prior.equals(child):
                raise WorkflowError(WorkflowError.ChildConflict)
            try:
                return prior.try_clone()
            except error:
                raise WorkflowError.from_memory(error)
    if terminal(state.runs.get(owner).status):
        raise WorkflowError(WorkflowError.TerminalRun)
    for index in range(len(state.runs)):
        if index == owner:
            continue
        for offset in range(len(state.runs.get(index).children)):
            if (
                state.runs.get(index)
                .children.get(offset)
                .handle.run.equals(child.handle.run)
            ):
                raise WorkflowError(WorkflowError.ChildConflict)
    var ancestor = owner
    var remaining = len(state.runs)
    while ancestor >= 0:
        if remaining == 0 or state.runs.get(ancestor).handle.run.equals(
            child.handle.run
        ):
            raise WorkflowError(WorkflowError.ChildConflict)
        remaining -= 1
        var next = -1
        for index in range(len(state.runs)):
            for offset in range(len(state.runs.get(index).children)):
                if (
                    state.runs.get(index)
                    .children.get(offset)
                    .handle.run.equals(state.runs.get(ancestor).handle.run)
                ):
                    next = index
                    break
            if next >= 0:
                break
        ancestor = next
    ref parent_row = row(state, owner)
    try:
        var charge = parent_row.prepare_history(
            state.capacity,
            identity1=child.handle.run.byte_length(),
            identity2=child.handle.definition.byte_length(),
            payload1=child.encoded_input.byte_length(),
        )
        var installed = child.try_clone()
        var output = child.try_clone()
        parent_row.children.try_reserve_additional(1)
        parent_row.children.push_reserved(installed^)
        parent_row.publish_history(charge)
        return output^
    except error:
        raise WorkflowError.from_memory(error)


def wait_child[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B], parent: K, child: K
) raises WorkflowError -> ChildWait[ChildTerminal[B]]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    var owner = find(state, parent)
    if owner < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    var linked = False
    for offset in range(len(state.runs.get(owner).children)):
        if state.runs.get(owner).children.get(offset).handle.run.equals(child):
            linked = True
    if not linked:
        raise WorkflowError(WorkflowError.ChildConflict)
    if terminal(state.runs.get(owner).status):
        raise WorkflowError(WorkflowError.TerminalRun)
    var target = find(state, child)
    if target >= 0 and terminal(state.runs.get(target).status):
        ref child_row = state.runs.get(target)
        var outcome = ChildTerminal[B].abandoned()
        try:
            if child_row.status == WorkflowStatus.Completed:
                outcome = ChildTerminal[B].completed(
                    child_row.outcome.value().try_clone()
                )
            elif child_row.status == WorkflowStatus.Cancelled:
                outcome = ChildTerminal[B].cancelled()
            var wake = WorkflowWakeReason[K](
                WorkflowWakeReason[K].Child, child.try_clone(), 0, 0
            )
            ref parent_row = row(state, owner)
            parent_row.waiting_on = None
            parent_row.wake_reason = wake^
            if parent_row.status == WorkflowStatus.Suspended:
                parent_row.status = WorkflowStatus.Ready
            return ChildWait[ChildTerminal[B]].terminal(outcome^)
        except error:
            raise WorkflowError.from_memory(error)
    try:
        var waiting = WorkflowWait[K](
            WorkflowWait[K].Child, child.try_clone(), 0, 0
        )
        ref parent_row = row(state, owner)
        parent_row.status = WorkflowStatus.Suspended
        parent_row.waiting_on = waiting^
        parent_row.wake_reason = None
        return ChildWait[ChildTerminal[B]].waiting()
    except error:
        raise WorkflowError.from_memory(error)


def cancel[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B], run: K, force: Bool = False
) raises WorkflowError -> Int:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    var root = find(state, run)
    if root < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    var children = descendants(state, run)
    if not force:
        for offset in range(len(children)):
            var index = find(state, children.get(offset))
            if (
                index >= 0
                and state.runs.get(index).status == WorkflowStatus.Running
            ):
                return CancellationOutcome.Active
    var status = state.runs.get(root).status
    if status == WorkflowStatus.Completed:
        return CancellationOutcome.AlreadyCompleted
    if status == WorkflowStatus.Cancelled:
        return CancellationOutcome.AlreadyCancelled
    if status == WorkflowStatus.Running and not force:
        return CancellationOutcome.Active
    var wakes: PreparedValues[Tuple[Int, K]]
    try:
        wakes = prepare_parent_wake(state, run)
    except error:
        raise WorkflowError.from_memory(error)
    ref selected = row(state, root)
    selected.status = WorkflowStatus.Cancelled
    selected.deadline = None
    selected.waiting_on = None
    selected.wake_reason = None
    for offset in range(len(children)):
        var index = find(state, children.get(offset))
        if (
            index >= 0
            and state.runs.get(index).status != WorkflowStatus.Completed
        ):
            ref child = row(state, index)
            child.status = WorkflowStatus.Cancelled
            child.deadline = None
            child.waiting_on = None
            child.wake_reason = None
    install_parent_wake(state, wakes^)
    return CancellationOutcome.Cancelled


def register_compensation[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B], run: K, identity: K, order: Int
) raises WorkflowError -> RecordedCompensation[K, B]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    if order <= 0 or order > Int(UInt32.max) or identity.byte_length() == 0:
        raise WorkflowError(WorkflowError.InvalidIdentity)
    var index = find(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = row(state, index)
    for offset in range(len(record.compensations)):
        ref prior = record.compensations.get(offset)
        if prior.identity.equals(identity):
            if prior.order != order:
                raise WorkflowError(WorkflowError.CompensationConflict)
            try:
                return prior.try_clone()
            except error:
                raise WorkflowError.from_memory(error)
    if terminal(record.status):
        raise WorkflowError(WorkflowError.TerminalRun)
    for offset in range(len(record.compensations)):
        if record.compensations.get(offset).order == order:
            raise WorkflowError(WorkflowError.CompensationConflict)
    try:
        var charge = record.prepare_history(
            state.capacity, identity1=identity.byte_length()
        )
        var installed = RecordedCompensation[K, B](
            identity.try_clone(), order, CompensationState[B].pending()
        )
        var output = installed.try_clone()
        record.compensations.try_reserve_additional(1)
        record.compensations.push_reserved(installed^)
        record.publish_history(charge)
        return output^
    except error:
        raise WorkflowError.from_memory(error)


def finish_compensation[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B],
    run: K,
    identity: K,
    outcome: EncodedWorkflowOutcome[B],
) raises WorkflowError -> RecordedCompensation[K, B]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    if (
        outcome.kind != EncodedWorkflowOutcome[B].Succeeded
        and outcome.kind != EncodedWorkflowOutcome[B].Failed
    ):
        raise WorkflowError(WorkflowError.InvalidTransition)
    var index = find(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = row(state, index)
    for offset in range(len(record.compensations)):
        ref prior = record.compensations.get(offset)
        if not prior.identity.equals(identity):
            continue
        if prior.state.outcome():
            if not prior.state.outcome().value().equals(outcome):
                raise WorkflowError(WorkflowError.CompensationConflict)
            try:
                return prior.try_clone()
            except error:
                raise WorkflowError.from_memory(error)
        try:
            var charge = record.prepare_history(
                state.capacity, payload1=outcome.payload.byte_length()
            )
            var installed = CompensationState[B].completed(outcome.try_clone())
            var output = RecordedCompensation[K, B](
                prior.identity.try_clone(),
                prior.order,
                CompensationState[B].completed(outcome.try_clone()),
            )
            var pointer = Pointer[RecordedCompensation[K, B], origin_of(state)](
                unsafe_from_address=Int(Pointer(to=prior))
            )
            pointer[].state = installed^
            record.publish_history(charge)
            return output^
        except error:
            raise WorkflowError.from_memory(error)
    raise WorkflowError(WorkflowError.CompensationConflict)


@fieldwise_init
struct _Order(ImplicitlyCopyable, Movable):
    var order: Int
    var index: Int


def _descending(left: _Order, right: _Order) -> Bool:
    return left.order > right.order


def pending_compensations[
    K: EncodedValue, B: EncodedValue
](
    state: _State[K, B], run: K, memory: PreparedMemory
) raises WorkflowError -> PreparedValues[RecordedCompensation[K, B]]:
    var index = find(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = state.runs.get(index)
    var count = 0
    for offset in range(len(record.compensations)):
        if record.compensations.get(offset).state.is_pending():
            count += 1
    try:
        var ordered = PreparedValues[_Order](memory, count)
        var output = PreparedValues[RecordedCompensation[K, B]](memory, count)
        for offset in range(len(record.compensations)):
            if record.compensations.get(offset).state.is_pending():
                ordered.append(
                    _Order(record.compensations.get(offset).order, offset)
                )
        var indices = ordered.mutable_span()
        sort(indices, _descending)
        for position in range(count):
            output.append(
                record.compensations.get(
                    ordered.as_span()[position].index
                ).try_clone()
            )
        return output^
    except error:
        raise WorkflowError.from_memory(error)


def inspect_race[
    K: EncodedValue, B: EncodedValue
](state: _State[K, B], run: K, identity: K) raises WorkflowError -> Optional[
    RecordedRace[K]
]:
    var index = find(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = state.runs.get(index)
    for offset in range(len(record.races)):
        if record.races.get(offset).identity.equals(identity):
            try:
                return record.races.get(offset).try_clone()
            except error:
                raise WorkflowError.from_memory(error)
    return None


def record_race[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B], run: K, race: RecordedRace[K]
) raises WorkflowError -> RecordedRace[K]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    if (
        race.attempt <= 0
        or race.attempt > Int(UInt32.max)
        or race.identity.byte_length() == 0
        or race.winner.byte_length() == 0
    ):
        raise WorkflowError(WorkflowError.InvalidIdentity)
    var index = find(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = row(state, index)
    for offset in range(len(record.races)):
        ref prior = record.races.get(offset)
        if prior.identity.equals(race.identity):
            if (
                not prior.winner.equals(race.winner)
                or prior.attempt != race.attempt
            ):
                raise WorkflowError(WorkflowError.RaceConflict)
            try:
                return prior.try_clone()
            except error:
                raise WorkflowError.from_memory(error)
    if terminal(record.status):
        raise WorkflowError(WorkflowError.TerminalRun)
    var found = False
    for offset in range(len(record.activities)):
        ref activity = record.activities.get(offset)
        if (
            activity.identity.equals(race.winner)
            and activity.attempt == race.attempt
        ):
            found = True
    if not found:
        raise WorkflowError(WorkflowError.RaceWinnerMissing)
    try:
        var charge = record.prepare_history(
            state.capacity,
            identity1=race.identity.byte_length(),
            identity2=race.winner.byte_length(),
        )
        var installed = race.try_clone()
        var output = race.try_clone()
        record.races.try_reserve_additional(1)
        record.races.push_reserved(installed^)
        record.publish_history(charge)
        return output^
    except error:
        raise WorkflowError.from_memory(error)
