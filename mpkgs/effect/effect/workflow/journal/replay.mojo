"""Validate retained replay records before publishing a reconstructed engine."""
from ..types import (
    WorkflowStoredValue,
    StoredWorkflowRegistration as WorkflowRegistration,
    WorkflowError,
    StoredWorkflowStatus as WorkflowStatus,
    StoredWorkflowWait as WorkflowWait,
    StoredWorkflowWakeReason as WorkflowWakeReason,
    EncodedWorkflowOutcome,
)
from ..engine import PreparedWorkflowEngine, _check_bytes
from ..history import StoredWorkflowSnapshot as WorkflowSnapshot, _Record
from .state import _Run
from ...memory.storage import PreparedMemory, MemoryError, _checked_add
from ...memory.buffer import PreparedValues
from ...time.duration import UtcMillis
from .migration import WorkflowReplayPolicy


def validate_records[
    K: WorkflowStoredValue, B: WorkflowStoredValue
](snapshot: WorkflowSnapshot[K, B]) raises WorkflowError:
    ref head = snapshot.header
    if (head.status == WorkflowStatus.Completed) != Bool(head.outcome):
        raise WorkflowError(WorkflowError.StateConflict)
    if (
        head.status == WorkflowStatus.Completed
        or head.status == WorkflowStatus.Cancelled
    ) and (head.deadline or head.waiting_on):
        raise WorkflowError(WorkflowError.StateConflict)
    if head.waiting_on:
        ref wait = head.waiting_on.value()
        if head.status != WorkflowStatus.Suspended:
            raise WorkflowError(WorkflowError.StateConflict)
        if (
            wait.kind == WorkflowWait[K].Signal
            and wait.version != head.handle.version
        ):
            raise WorkflowError(WorkflowError.DefinitionMismatch)
        if wait.kind == WorkflowWait[K].Deadline:
            if not head.deadline:
                raise WorkflowError(WorkflowError.StateConflict)
            if (
                not wait.identity.equals(head.deadline.value().identity)
                or Int64(wait.at) != head.deadline.value().at.value()
            ):
                raise WorkflowError(WorkflowError.StateConflict)
        if wait.kind == WorkflowWait[K].Child:
            var found = False
            for i in range(len(snapshot.children)):
                if snapshot.children._unsafe_at(i).handle.run.equals(
                    wait.identity
                ):
                    found = True
            if not found:
                raise WorkflowError(WorkflowError.ChildConflict)
    if head.status == WorkflowStatus.Suspended and head.wake_reason:
        raise WorkflowError(WorkflowError.StateConflict)
    for i in range(len(snapshot.activities)):
        ref current = snapshot.activities._unsafe_at(i)
        if current.attempt <= 0:
            raise WorkflowError(WorkflowError.ActivityAttemptConflict)
        for j in range(i):
            ref prior = snapshot.activities._unsafe_at(j)
            if (
                current.identity.equals(prior.identity)
                and prior.attempt >= current.attempt
            ):
                raise WorkflowError(WorkflowError.ActivityAttemptConflict)
    for i in range(len(snapshot.signals)):
        ref current = snapshot.signals._unsafe_at(i)
        if current.version != head.handle.version:
            raise WorkflowError(WorkflowError.DefinitionMismatch)
        for j in range(i):
            if current.identity.equals(snapshot.signals._unsafe_at(j).identity):
                raise WorkflowError(WorkflowError.SignalConflict)
    for i in range(len(snapshot.compensations)):
        ref current = snapshot.compensations._unsafe_at(i)
        if current.order <= 0:
            raise WorkflowError(WorkflowError.CompensationConflict)
        for j in range(i):
            ref prior = snapshot.compensations._unsafe_at(j)
            if (
                current.identity.equals(prior.identity)
                or current.order == prior.order
            ):
                raise WorkflowError(WorkflowError.CompensationConflict)
    for i in range(len(snapshot.races)):
        ref current = snapshot.races._unsafe_at(i)
        for j in range(i):
            if current.identity.equals(snapshot.races._unsafe_at(j).identity):
                raise WorkflowError(WorkflowError.RaceConflict)
        var found = False
        for j in range(len(snapshot.activities)):
            ref activity = snapshot.activities._unsafe_at(j)
            if (
                current.winner.equals(activity.identity)
                and current.attempt == activity.attempt
            ):
                found = True
        if not found:
            raise WorkflowError(WorkflowError.RaceWinnerMissing)


def _array[
    T: _Record, //, capacity: Int
](values: PreparedValues[T]) raises MemoryError -> Array[Optional[T], capacity]:
    if len(values) > capacity:
        raise MemoryError(MemoryError.NoSlot, len(values), capacity)
    var result = Array[Optional[T], capacity]()
    for i in range(len(values)):
        result[i] = values._unsafe_at(i).try_clone()
    return result^


def _limits[
    K: WorkflowStoredValue, B: WorkflowStoredValue
](
    snapshot: WorkflowSnapshot[K, B], identities: Int, payloads: Int
) raises WorkflowError:
    ref head = snapshot.header
    _check_bytes(head.handle.run.byte_length(), identities)
    _check_bytes(head.handle.definition.byte_length(), identities)
    _check_bytes(head.compatibility.byte_length(), payloads)
    _check_bytes(head.encoded_input.byte_length(), payloads)
    if head.outcome:
        _check_bytes(head.outcome.value().payload.byte_length(), payloads)
    if head.deadline:
        _check_bytes(head.deadline.value().identity.byte_length(), identities)
    if head.waiting_on:
        _check_bytes(head.waiting_on.value().identity.byte_length(), identities)
    if head.wake_reason and head.wake_reason.value().identity:
        _check_bytes(
            head.wake_reason.value().identity.value().byte_length(), identities
        )
    for i in range(len(snapshot.activities)):
        ref record = snapshot.activities._unsafe_at(i)
        _check_bytes(record.identity.byte_length(), identities)
        _check_bytes(record.encoded_input.byte_length(), payloads)
        _check_bytes(record.outcome.payload.byte_length(), payloads)
    for i in range(len(snapshot.children)):
        ref record = snapshot.children._unsafe_at(i)
        _check_bytes(record.handle.run.byte_length(), identities)
        _check_bytes(record.handle.definition.byte_length(), identities)
        _check_bytes(record.encoded_input.byte_length(), payloads)
    for i in range(len(snapshot.signals)):
        ref record = snapshot.signals._unsafe_at(i)
        _check_bytes(record.identity.byte_length(), identities)
        _check_bytes(record.payload.byte_length(), payloads)
    for i in range(len(snapshot.compensations)):
        ref record = snapshot.compensations._unsafe_at(i)
        _check_bytes(record.identity.byte_length(), identities)
        if record.state.outcome():
            _check_bytes(
                record.state.outcome().value().payload.byte_length(), payloads
            )
    for i in range(len(snapshot.races)):
        ref record = snapshot.races._unsafe_at(i)
        _check_bytes(record.identity.byte_length(), identities)
        _check_bytes(record.winner.byte_length(), identities)


def _checked_restore[
    K: WorkflowStoredValue, B: WorkflowStoredValue, history: Int
](
    snapshot: WorkflowSnapshot[K, B],
    identity_limit: Int,
    payload_limit: Int,
    run_limit: Int,
) raises WorkflowError -> _Run[K, B, history]:
    validate_records(snapshot)
    _limits(snapshot, identity_limit, payload_limit)
    try:
        var restored = _restore_run[K, B, history](snapshot)
        if restored.retained_bytes > run_limit:
            raise MemoryError(
                MemoryError.ValueTooLarge, restored.retained_bytes, run_limit
            )
        return restored^
    except error:
        raise WorkflowError.from_memory(error)


def _restore_run[
    K: WorkflowStoredValue, B: WorkflowStoredValue, history: Int
](snapshot: WorkflowSnapshot[K, B]) raises MemoryError -> _Run[K, B, history]:
    var header = snapshot.head()
    var handle, compatibility, input, outcome, status, execution, revision, waiting, wake, deadline = (
        header^.into_parts()
    )
    if status == WorkflowStatus.Running or status == WorkflowStatus.Abandoned:
        status = WorkflowStatus.Ready
    var retained = input.byte_length()
    if outcome:
        retained = _checked_add(retained, outcome.value().payload.byte_length())
    for i in range(len(snapshot.activities)):
        retained = _checked_add(
            retained,
            snapshot.activities._unsafe_at(i).encoded_input.byte_length(),
        )
        retained = _checked_add(
            retained,
            snapshot.activities._unsafe_at(i).outcome.payload.byte_length(),
        )
    for i in range(len(snapshot.children)):
        retained = _checked_add(
            retained,
            snapshot.children._unsafe_at(i).encoded_input.byte_length(),
        )
    for i in range(len(snapshot.signals)):
        retained = _checked_add(
            retained, snapshot.signals._unsafe_at(i).payload.byte_length()
        )
    for i in range(len(snapshot.compensations)):
        ref completed = snapshot.compensations._unsafe_at(i).state.outcome()
        if completed:
            retained = _checked_add(
                retained, completed.value().payload.byte_length()
            )
    var result = _Run[K, B, history](
        handle^,
        input^,
        compatibility^,
        status,
        execution,
        0,
        retained,
        _array[history](snapshot.activities),
        outcome^,
    )
    result.children = _array[history](snapshot.children)
    result.signals = _array[history](snapshot.signals)
    result.compensations = _array[history](snapshot.compensations)
    result.races = _array[history](snapshot.races)
    result.waiting_on = waiting^
    result.wake_reason = wake^
    result.deadline = deadline^
    return result^


def from_snapshots[
    K: WorkflowStoredValue,
    B: WorkflowStoredValue,
    definitions: Int,
    runs: Int,
    history: Int,
](
    registrations: Span[mut=False, WorkflowRegistration[K, B], _],
    snapshots: Span[mut=False, WorkflowSnapshot[K, B], _],
    memory: PreparedMemory,
    identity_limit: Int,
    payload_limit: Int,
    run_limit: Int,
    policy: WorkflowReplayPolicy[K, B] = WorkflowReplayPolicy[K, B].strict(),
    now: Optional[UtcMillis] = None,
) raises WorkflowError -> PreparedWorkflowEngine[
    K, B, definitions, runs, history
]:
    # No partially reconstructed engine escapes on validation or physical refusal.
    for i in range(len(registrations)):
        for j in range(i):
            if registrations[i].version == registrations[
                j
            ].version and registrations[i].identity.equals(
                registrations[j].identity
            ):
                raise WorkflowError(WorkflowError.DefinitionConflict)
    policy.validate(registrations)
    var engine: PreparedWorkflowEngine[K, B, definitions, runs, history]
    try:
        engine = PreparedWorkflowEngine[
            K, B, definitions, runs, history
        ].prepare(memory, identity_limit, payload_limit, run_limit)
    except error:
        raise WorkflowError.from_memory(error)
    for i in range(len(registrations)):
        engine.register_now(registrations[i])
    if len(snapshots) > runs:
        raise WorkflowError.from_memory(
            MemoryError(MemoryError.NoSlot, len(snapshots), runs)
        )
    var state = engine._state._unsafe_mut_pointer()
    for i in range(len(snapshots)):
        ref original = snapshots[i]
        var compatible = False
        for j in range(len(registrations)):
            ref definition = registrations[j]
            if (
                original.header.handle.definition.equals(definition.identity)
                and original.header.handle.version == definition.version
                and original.header.compatibility.equals(
                    definition.compatibility
                )
            ):
                compatible = True
        for j in range(i):
            if original.header.handle.run.equals(
                snapshots[j].header.handle.run
            ):
                raise WorkflowError(WorkflowError.RunConflict)
        if compatible:
            state[].run_table[i] = _checked_restore[K, B, history](
                original, identity_limit, payload_limit, run_limit
            )
        else:
            var migrated = policy.apply(original, memory)
            state[].run_table[i] = _checked_restore[K, B, history](
                migrated, identity_limit, payload_limit, run_limit
            )
    # A child has one parent; links to already-started runs must retain identity/input.
    for i in range(len(snapshots)):
        ref parent_run = state[].run_table[i].value()
        for j in range(history):
            if not parent_run.children[j]:
                continue
            ref child = parent_run.children[j].value()
            if child.handle.run.equals(parent_run.handle.run):
                raise WorkflowError(WorkflowError.ChildConflict)
            for p in range(len(snapshots)):
                ref target = state[].run_table[p].value()
                if child.handle.run.equals(target.handle.run):
                    if not child.handle.equals(
                        target.handle
                    ) or not child.encoded_input.equals(target.input):
                        raise WorkflowError(WorkflowError.ChildConflict)
                for c in range(history):
                    if (
                        target.children[c]
                        and (p != i or c != j)
                        and child.handle.run.equals(
                            target.children[c].value().handle.run
                        )
                    ):
                        raise WorkflowError(WorkflowError.ChildConflict)
        var current = i
        for step in range(len(snapshots) + 1):
            var parent = -1
            for p in range(len(snapshots)):
                ref candidate = state[].run_table[p].value()
                for c in range(history):
                    if candidate.children[c] and candidate.children[
                        c
                    ].value().handle.run.equals(
                        state[].run_table[current].value().handle.run
                    ):
                        parent = p
            if parent < 0:
                break
            if step == len(snapshots):
                raise WorkflowError(WorkflowError.ChildConflict)
            current = parent
    # Recovery leaves execution ownership intact; subsequent Running claims fence anew.
    for i in range(len(snapshots)):
        ref record = state[].run_table[i].value()
        if record.status != WorkflowStatus.Suspended or not record.waiting_on:
            continue
        ref wait = record.waiting_on.value()
        var due = False
        if wait.kind == WorkflowWait[K].Signal:
            for j in range(history):
                if (
                    record.signals[j]
                    and record.signals[j].value().identity.equals(wait.identity)
                    and record.signals[j].value().version == wait.version
                ):
                    due = True
        elif wait.kind == WorkflowWait[K].Deadline:
            due = Bool(now) and Int64(wait.at) <= now.value().value()
        elif wait.kind == WorkflowWait[K].Child:
            due = True
            for j in range(len(snapshots)):
                ref child = state[].run_table[j].value()
                if child.handle.run.equals(wait.identity):
                    due = (
                        child.status == WorkflowStatus.Completed
                        or child.status == WorkflowStatus.Cancelled
                        or child.status == WorkflowStatus.Abandoned
                    )
        if due:
            try:
                record.wake_reason = WorkflowWakeReason[K](
                    wait.kind, wait.identity.try_clone(), wait.version, wait.at
                )
            except error:
                raise WorkflowError.from_memory(error)
            record.waiting_on = None
            record.status = WorkflowStatus.Ready
    return engine^
