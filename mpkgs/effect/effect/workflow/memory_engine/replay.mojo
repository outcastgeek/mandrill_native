"""Ordinary selected-R reconstruction without prepared table/history limits."""
from std.utils.lock import BlockingScopedLock
from .runtime import MemoryWorkflowEngine
from .state import _Run, _State
from ...cache.index import CacheList
from ...core.encoded import EncodedValue
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues
from ...time.duration import UtcMillis
from ..types import (
    StoredWorkflowRegistration as WorkflowRegistration,
    WorkflowError,
    StoredWorkflowStatus as WorkflowStatus,
    StoredWorkflowWait as WorkflowWait,
    StoredWorkflowWakeReason as WorkflowWakeReason,
)
from ..history import StoredWorkflowSnapshot as WorkflowSnapshot, _Record
from ..journal.replay import validate_records
from ..journal.migration import WorkflowReplayPolicy


def _records[
    T: _Record
](
    source: PreparedValues[T], memory: PreparedMemory
) raises MemoryError -> CacheList[T]:
    var result = CacheList[T](memory)
    result.try_reserve_additional(len(source))
    for index in range(len(source)):
        result.push_reserved(source._unsafe_at(index).try_clone())
    return result^


def _restore_run[
    K: EncodedValue, B: EncodedValue
](
    snapshot: WorkflowSnapshot[K, B], memory: PreparedMemory
) raises MemoryError -> _Run[K, B]:
    var head = snapshot.head()
    var handle, compatibility, input, outcome, status, execution, revision, waiting, wake, deadline = (
        head^.into_parts()
    )
    var result = _Run[K, B](handle^, input^, compatibility^, memory)
    result.status = (
        WorkflowStatus.Ready if status == WorkflowStatus.Running
        or status == WorkflowStatus.Abandoned else status
    )
    result.execution = execution
    # The reference ordinary Run::from_snapshot starts fresh accounting. Its
    # actual growing owners still retain every reconstructed metadata record.
    result.revision = 0
    result.retained_bytes = 0
    result.activities = _records(snapshot.activities, memory)
    result.children = _records(snapshot.children, memory)
    result.signals = _records(snapshot.signals, memory)
    result.compensations = _records(snapshot.compensations, memory)
    result.races = _records(snapshot.races, memory)
    result.outcome = outcome^
    result.deadline = deadline^
    result.waiting_on = waiting^
    result.wake_reason = wake^
    return result^


def _validate_links[
    K: EncodedValue, B: EncodedValue
](state: _State[K, B]) raises WorkflowError:
    for parent_index in range(len(state.runs)):
        ref parent = state.runs.get(parent_index)
        for offset in range(len(parent.children)):
            ref child = parent.children.get(offset)
            if child.handle.run.equals(parent.handle.run):
                raise WorkflowError(WorkflowError.ChildConflict)
            for target_index in range(len(state.runs)):
                ref target = state.runs.get(target_index)
                if child.handle.run.equals(target.handle.run):
                    if not child.handle.equals(
                        target.handle
                    ) or not child.encoded_input.equals(target.input):
                        raise WorkflowError(WorkflowError.ChildConflict)
                for other_offset in range(len(target.children)):
                    if (
                        target_index != parent_index or other_offset != offset
                    ) and child.handle.run.equals(
                        target.children.get(other_offset).handle.run
                    ):
                        raise WorkflowError(WorkflowError.ChildConflict)
        var current = parent_index
        var steps = 0
        while True:
            var owner = -1
            for candidate_index in range(len(state.runs)):
                ref candidate = state.runs.get(candidate_index)
                for child_index in range(len(candidate.children)):
                    if candidate.children.get(child_index).handle.run.equals(
                        state.runs.get(current).handle.run
                    ):
                        owner = candidate_index
            if owner < 0:
                break
            if steps == len(state.runs):
                raise WorkflowError(WorkflowError.ChildConflict)
            current = owner
            steps += 1


def _recover_waits[
    K: EncodedValue, B: EncodedValue
](mut state: _State[K, B], now: Optional[UtcMillis]) raises MemoryError:
    for index in range(len(state.runs)):
        ref record = state.runs.get(index)
        if record.status != WorkflowStatus.Suspended or not record.waiting_on:
            continue
        ref waiting = record.waiting_on.value()
        var due = False
        if waiting.kind == WorkflowWait[K].Signal:
            for offset in range(len(record.signals)):
                ref signal = record.signals.get(offset)
                if (
                    signal.identity.equals(waiting.identity)
                    and signal.version == waiting.version
                ):
                    due = True
        elif waiting.kind == WorkflowWait[K].Deadline:
            due = Bool(now) and Int64(waiting.at) <= now.value().value()
        elif waiting.kind == WorkflowWait[K].Child:
            due = True
            for child_index in range(len(state.runs)):
                ref child = state.runs.get(child_index)
                if child.handle.run.equals(waiting.identity):
                    due = (
                        child.status == WorkflowStatus.Completed
                        or child.status == WorkflowStatus.Cancelled
                        or child.status == WorkflowStatus.Abandoned
                    )
        if due:
            var wake = WorkflowWakeReason[K](
                waiting.kind,
                waiting.identity.try_clone(),
                waiting.version,
                waiting.at,
            )
            ref installed = state.runs.ordinary.mutable_span()[index]
            installed.wake_reason = wake^
            installed.waiting_on = None
            installed.status = WorkflowStatus.Ready


def from_registered_snapshots[
    K: EncodedValue, B: EncodedValue
](
    registrations: Span[mut=False, WorkflowRegistration[K, B], _],
    snapshots: Span[mut=False, WorkflowSnapshot[K, B], _],
    memory: PreparedMemory,
    policy: WorkflowReplayPolicy[K, B] = WorkflowReplayPolicy[K, B].strict(),
    now: Optional[UtcMillis] = None,
) raises WorkflowError -> MemoryWorkflowEngine[K, B]:
    for index in range(len(registrations)):
        for prior in range(index):
            if registrations[index].version == registrations[
                prior
            ].version and registrations[index].identity.equals(
                registrations[prior].identity
            ):
                raise WorkflowError(WorkflowError.DefinitionConflict)
    policy.validate(registrations)
    var engine: MemoryWorkflowEngine[K, B]
    try:
        engine = MemoryWorkflowEngine[K, B].new(memory)
    except error:
        raise WorkflowError.from_memory(error)
    for index in range(len(registrations)):
        engine.register_now(registrations[index])
    for index in range(len(snapshots)):
        ref original = snapshots[index]
        var compatible = False
        for definition_index in range(len(registrations)):
            ref definition = registrations[definition_index]
            if (
                original.header.handle.definition.equals(definition.identity)
                and original.header.handle.version == definition.version
                and original.header.compatibility.equals(
                    definition.compatibility
                )
            ):
                compatible = True
        var row: _Run[K, B]
        if compatible:
            validate_records(original)
            try:
                row = _restore_run(original, memory)
            except error:
                raise WorkflowError.from_memory(error)
        else:
            var migrated = policy.apply(original, memory)
            validate_records(migrated)
            try:
                row = _restore_run(migrated, memory)
            except error:
                raise WorkflowError.from_memory(error)
        # No engine alias has escaped. Publish each fully owned row only after
        # migration, validation and all five history-owner preparations succeed.
        var state = engine._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            for prior in range(len(state[].runs)):
                if row.handle.run.equals(state[].runs.get(prior).handle.run):
                    raise WorkflowError(WorkflowError.RunConflict)
            try:
                state[].runs.try_reserve_additional(1)
                state[].runs.push_reserved(row^)
            except error:
                raise WorkflowError.from_memory(error)
    var state = engine._state._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=state[].gate)):
        _validate_links(state[])
        try:
            _recover_waits(state[], now)
        except error:
            raise WorkflowError.from_memory(error)
    return engine^


def from_snapshots[
    K: EncodedValue, B: EncodedValue
](
    registrations: Span[mut=False, WorkflowRegistration[K, B], _],
    snapshots: Span[mut=False, WorkflowSnapshot[K, B], _],
    memory: PreparedMemory,
    policy: WorkflowReplayPolicy[K, B] = WorkflowReplayPolicy[K, B].strict(),
    now: Optional[UtcMillis] = None,
) raises WorkflowError -> MemoryWorkflowEngine[K, B]:
    return from_registered_snapshots(
        registrations, snapshots, memory, policy, now
    )


__extension MemoryWorkflowEngine:
    @staticmethod
    def restore(
        registrations: Span[mut=False, WorkflowRegistration[Self.K, Self.B], _],
        snapshots: Span[mut=False, WorkflowSnapshot[Self.K, Self.B], _],
        memory: PreparedMemory,
    ) raises WorkflowError -> Self:
        return from_registered_snapshots(registrations, snapshots, memory)

    @staticmethod
    def restore_at(
        registrations: Span[mut=False, WorkflowRegistration[Self.K, Self.B], _],
        snapshots: Span[mut=False, WorkflowSnapshot[Self.K, Self.B], _],
        now: UtcMillis,
        memory: PreparedMemory,
    ) raises WorkflowError -> Self:
        return from_registered_snapshots(
            registrations,
            snapshots,
            memory,
            WorkflowReplayPolicy[Self.K, Self.B].strict(),
            Optional(now),
        )

    @staticmethod
    def restore_with_policy(
        registrations: Span[mut=False, WorkflowRegistration[Self.K, Self.B], _],
        snapshots: Span[mut=False, WorkflowSnapshot[Self.K, Self.B], _],
        policy: WorkflowReplayPolicy[Self.K, Self.B],
        memory: PreparedMemory,
    ) raises WorkflowError -> Self:
        return from_registered_snapshots(
            registrations, snapshots, memory, policy
        )

    @staticmethod
    def restore_with_policy_at(
        registrations: Span[mut=False, WorkflowRegistration[Self.K, Self.B], _],
        snapshots: Span[mut=False, WorkflowSnapshot[Self.K, Self.B], _],
        policy: WorkflowReplayPolicy[Self.K, Self.B],
        now: UtcMillis,
        memory: PreparedMemory,
    ) raises WorkflowError -> Self:
        return from_registered_snapshots(
            registrations, snapshots, memory, policy, Optional(now)
        )
