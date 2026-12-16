"""Workflow inventory uses caller authority for ordinary growth or prepared storage."""
from std.utils.lock import BlockingScopedLock
from std.utils import Variant
from std.builtin.rebind import rebind_var
from ...core.identity import _ErasedIdentity
from ..snapshot import WorkflowSnapshot as TypedWorkflowSnapshot
from ..typed import WorkflowRegistration as TypedWorkflowRegistration
from .state import _State, _Run, check_identity, payload_bytes
from .capacity import PreparedWorkflowCapacity
from .prepared_storage import PreparedWorkflowStorage
from ...memory.storage import MemoryPlan
from ...core.encoded import EncodedValue
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..types import (
    WorkflowError,
    StoredWorkflowRegistration as WorkflowRegistration,
    StoredWorkflowHandle as WorkflowHandle,
    StoredWorkflowHead as WorkflowHead,
    StoredWorkflowStatus as WorkflowStatus,
    StoredWorkflowCheckpoint as WorkflowCheckpoint,
    EncodedWorkflowOutcome,
    StoredRecordedActivity as RecordedActivity,
    StoredRecordedSignal as RecordedSignal,
    StoredRecordedChild as RecordedChild,
    StoredRecordedCompensation as RecordedCompensation,
    StoredRecordedRace as RecordedRace,
    WorkflowEngine,
    StoredRecordedDeadline as RecordedDeadline,
    DeadlineWait,
    StoredDeadlineClear as DeadlineClear,
    StoredDeadlineWake as DeadlineWake,
)
from ..history import (
    StoredWorkflowSnapshot as WorkflowSnapshot,
    PreparedWorkflowHistoryError,
)
from .pages import PreparedWorkflowHistoryCursor, PreparedWorkflowHistoryPage
from ...memory.buffer import PreparedValues
from ...time.duration import UtcMillis
from ..journal.shutdown import WorkflowShutdownPolicy, WorkflowShutdownReport
from . import observation as _observation
from . import journal as _journal


struct MemoryWorkflowEngine[K: EncodedValue, B: EncodedValue](
    UnsafeAuditedCapture, WorkflowEngine
):
    comptime Error = WorkflowError
    comptime Key = Self.K
    comptime Bytes = Self.B
    var _state: SharedSlot[_State[Self.K, Self.B]]

    def __init__(
        out self, *, var unsafe_state: SharedSlot[_State[Self.K, Self.B]]
    ):
        self._state = unsafe_state^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_State[Self.K, Self.B]]()

    @staticmethod
    def new(memory: PreparedMemory) raises MemoryError -> Self:
        var frame = memory.reserve[_State[Self.K, Self.B]]()
        return Self(
            unsafe_state=frame
            ^.initialize(_State[Self.K, Self.B](memory)).share()
        )

    @staticmethod
    def default(memory: PreparedMemory) raises MemoryError -> Self:
        return Self.new(memory)

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedWorkflowCapacity,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        var storage = PreparedWorkflowStorage[Self.K, Self.B].prepare(
            plan, capacity
        )
        var frame = controls.reserve[_State[Self.K, Self.B]]()
        return Self(
            unsafe_state=frame
            ^.initialize(_State[Self.K, Self.B](storage^, controls)).share()
        )

    def read_history_page(
        self,
        run: Self.K,
        cursor: Optional[PreparedWorkflowHistoryCursor[Self.K, Self.B]],
        limit: Int,
    ) raises PreparedWorkflowHistoryError -> PreparedWorkflowHistoryPage[
        Self.K, Self.B
    ]:
        from .pages import read_history_page

        return read_history_page(self, run, cursor, limit)

    def snapshot_all(
        self,
        mut output: PreparedValues[WorkflowSnapshot[Self.K, Self.B]],
        memory: PreparedMemory,
    ) raises MemoryError:
        from ..catalog import snapshot_all_ordinary

        snapshot_all_ordinary(self._state, output, memory)

    def definitions(
        self,
        mut output: PreparedValues[WorkflowRegistration[Self.K, Self.B]],
        memory: PreparedMemory,
    ) raises MemoryError:
        from ..catalog import definitions_ordinary

        definitions_ordinary(self._state, output, memory)

    def snapshot_all(
        self,
        mut output: PreparedValues[TypedWorkflowSnapshot[Self.B]],
        memory: PreparedMemory,
    ) raises Variant[WorkflowError, MemoryError] where (
        Self.K == _ErasedIdentity
    ):
        from ..typed_catalog import snapshot_all

        var raw = PreparedValues[WorkflowSnapshot[Self.K, Self.B]](
            memory, output.capacity() - len(output)
        )
        self.snapshot_all(raw, memory)
        comptime assert Self.K == _ErasedIdentity
        snapshot_all[Self.B](
            rebind_var[
                PreparedValues[WorkflowSnapshot[_ErasedIdentity, Self.B]]
            ](raw^),
            output,
            memory,
        )

    def definitions(
        self,
        mut output: PreparedValues[TypedWorkflowRegistration[Self.B]],
        memory: PreparedMemory,
    ) raises Variant[WorkflowError, MemoryError] where (
        Self.K == _ErasedIdentity
    ):
        from ..typed_catalog import definitions

        var raw = PreparedValues[WorkflowRegistration[Self.K, Self.B]](
            memory, output.capacity() - len(output)
        )
        self.definitions(raw, memory)
        comptime assert Self.K == _ErasedIdentity
        definitions[Self.B](
            rebind_var[
                PreparedValues[WorkflowRegistration[_ErasedIdentity, Self.B]]
            ](raw^),
            output,
            memory,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_state=self._state.try_clone())

    def register_now(
        self, registration: WorkflowRegistration[Self.K, Self.B]
    ) raises WorkflowError:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            if (
                registration.version <= 0
                or registration.version > Int(UInt32.max)
                or registration.identity.byte_length() == 0
            ):
                raise WorkflowError(WorkflowError.InvalidIdentity)
            for index in range(len(state[].definitions)):
                ref prior = state[].definitions.get(index)
                if (
                    prior.version == registration.version
                    and prior.identity.equals(registration.identity)
                ):
                    if not prior.compatibility.equals(
                        registration.compatibility
                    ):
                        raise WorkflowError(WorkflowError.DefinitionConflict)
                    return
            try:
                check_identity(
                    state[].capacity, registration.identity.byte_length()
                )
                if (
                    state[].capacity
                    and registration.compatibility.byte_length()
                    > state[].capacity.value().bytes_per_payload
                ):
                    raise MemoryError(
                        MemoryError.ValueTooLarge,
                        registration.compatibility.byte_length(),
                        state[].capacity.value().bytes_per_payload,
                    )
                var owned = WorkflowRegistration[Self.K, Self.B](
                    registration.identity.try_clone(),
                    registration.version,
                    registration.compatibility.try_clone(),
                )
                state[].definitions.try_reserve_additional(1)
                state[].definitions.push_reserved(owned^)
            except error:
                raise WorkflowError.from_memory(error)

    def start_now(
        self, handle: WorkflowHandle[Self.K], input: Self.B
    ) raises WorkflowError -> WorkflowHead[Self.K, Self.B]:
        return self._start_projected[
            NoneType, WorkflowHead[Self.K, Self.B], _head[Self.K, Self.B]
        ](handle, input, None)

    def start_snapshot_now(
        self,
        handle: WorkflowHandle[Self.K],
        input: Self.B,
        memory: PreparedMemory,
    ) raises WorkflowError -> WorkflowSnapshot[Self.K, Self.B]:
        return self._start_projected[
            PreparedMemory,
            WorkflowSnapshot[Self.K, Self.B],
            _snapshot[Self.K, Self.B],
        ](handle, input, memory)

    def _start_projected[
        C: Movable & Deinitable,
        O: Movable & Deinitable,
        project: def(
            C, _Run[Self.K, Self.B], var WorkflowHead[Self.K, Self.B]
        ) thin raises MemoryError -> O,
    ](
        self, handle: WorkflowHandle[Self.K], input: Self.B, capture: C
    ) raises WorkflowError -> O:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            if (
                handle.version <= 0
                or handle.version > Int(UInt32.max)
                or handle.run.byte_length() == 0
                or handle.definition.byte_length() == 0
            ):
                raise WorkflowError(WorkflowError.InvalidIdentity)
            var definition = -1
            for index in range(len(state[].definitions)):
                ref registered = state[].definitions.get(index)
                if (
                    registered.version == handle.version
                    and registered.identity.equals(handle.definition)
                ):
                    definition = index
                    break
            if definition < 0:
                raise WorkflowError(WorkflowError.DefinitionMismatch)
            for index in range(len(state[].runs)):
                ref prior = state[].runs.get(index)
                if prior.handle.run.equals(handle.run):
                    if (
                        not prior.handle.equals(handle)
                        or not prior.input.equals(input)
                        or not prior.compatibility.equals(
                            state[].definitions.get(definition).compatibility
                        )
                    ):
                        raise WorkflowError(WorkflowError.RunConflict)
                    try:
                        return project(capture, prior, prior.head())
                    except error:
                        raise WorkflowError.from_memory(error)
            try:
                var record: _Run[Self.K, Self.B]
                if state[].prepared:
                    check_identity(state[].capacity, handle.run.byte_length())
                    check_identity(
                        state[].capacity, handle.definition.byte_length()
                    )
                    var retained = payload_bytes(
                        state[].capacity, 0, input.byte_length()
                    )
                    var histories = state[].prepared.value().histories()
                    record = _Run[Self.K, Self.B](
                        handle.try_clone(),
                        input.try_clone(),
                        state[]
                        .definitions.get(definition)
                        .compatibility.try_clone(),
                        histories^,
                        retained,
                    )
                else:
                    record = _Run[Self.K, Self.B](
                        handle.try_clone(),
                        input.try_clone(),
                        state[]
                        .definitions.get(definition)
                        .compatibility.try_clone(),
                        state[].memory,
                    )
                var output = project(capture, record, record.head())
                state[].runs.try_reserve_additional(1)
                state[].runs.push_reserved(record^)
                return output^
            except error:
                raise WorkflowError.from_memory(error)

    def inspect_now(
        self, run: Self.K
    ) raises WorkflowError -> Optional[WorkflowHead[Self.K, Self.B]]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            for index in range(len(state[].runs)):
                ref row = state[].runs.get(index)
                if row.handle.run.equals(run):
                    try:
                        return Optional[WorkflowHead[Self.K, Self.B]](
                            value=row.head()
                        )
                    except error:
                        raise WorkflowError.from_memory(error)
            return None

    @staticmethod
    def _transition_record_projected[
        C: Movable & Deinitable,
        O: Movable & Deinitable,
        project: def(
            C, _Run[Self.K, Self.B], var WorkflowHead[Self.K, Self.B]
        ) thin raises MemoryError -> O,
    ](
        mut record: _Run[Self.K, Self.B],
        expected: WorkflowCheckpoint,
        next_status: Int,
        capture: C,
        expected_outcome: Optional[EncodedWorkflowOutcome[Self.B]] = None,
    ) raises WorkflowError -> O:
        if (
            record.status != expected.status
            or record.execution != expected.execution
        ):
            raise WorkflowError(WorkflowError.StateConflict)
        # The public Completed checkpoint includes its encoded outcome. This
        # comparison precedes terminal rejection, under the same state gate.
        if expected_outcome:
            if not record.outcome or not record.outcome.value().equals(
                expected_outcome.value()
            ):
                raise WorkflowError(WorkflowError.StateConflict)
        if _journal.terminal(record.status):
            raise WorkflowError(WorkflowError.TerminalRun)
        if not (
            (
                record.status == WorkflowStatus.Ready
                and next_status == WorkflowStatus.Running
            )
            or (
                (
                    record.status == WorkflowStatus.Running
                    or record.status == WorkflowStatus.Suspended
                )
                and next_status == WorkflowStatus.Ready
            )
            or (
                record.status == WorkflowStatus.Running
                and next_status == WorkflowStatus.Suspended
            )
        ):
            raise WorkflowError(WorkflowError.InvalidTransition)
        if (
            next_status == WorkflowStatus.Running
            and record.execution == UInt64.max
        ):
            raise WorkflowError(WorkflowError.ExecutionExhausted)
        try:
            var head = record.head()
            head.status = next_status
            head.execution += UInt64(next_status == WorkflowStatus.Running)
            if next_status == WorkflowStatus.Running:
                head.wake_reason = None
            elif next_status == WorkflowStatus.Ready:
                head.waiting_on = None
                if expected.status == WorkflowStatus.Suspended:
                    head.wake_reason = WorkflowWakeReason[Self.K](
                        WorkflowWakeReason[Self.K].Manual, None, 0, 0
                    )
            var output = project(capture, record, head^)
            record.status = next_status
            record.execution += UInt64(next_status == WorkflowStatus.Running)
            if next_status == WorkflowStatus.Running:
                record.wake_reason = None
            elif next_status == WorkflowStatus.Ready:
                record.waiting_on = None
                if expected.status == WorkflowStatus.Suspended:
                    record.wake_reason = WorkflowWakeReason[Self.K](
                        WorkflowWakeReason[Self.K].Manual, None, 0, 0
                    )
            return output^
        except error:
            raise WorkflowError.from_memory(error)

    def _transition_projected[
        C: Movable & Deinitable,
        O: Movable & Deinitable,
        project: def(
            C, _Run[Self.K, Self.B], var WorkflowHead[Self.K, Self.B]
        ) thin raises MemoryError -> O,
    ](
        self,
        run: Self.K,
        expected: WorkflowCheckpoint,
        next_status: Int,
        capture: C,
        expected_outcome: Optional[EncodedWorkflowOutcome[Self.B]] = None,
    ) raises WorkflowError -> O:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            var index = _journal.find(state[], run)
            if index < 0:
                raise WorkflowError(WorkflowError.MissingRun)
            return Self._transition_record_projected[C, O, project](
                _journal.row(state[], index),
                expected,
                next_status,
                capture,
                expected_outcome,
            )

    def transition_now(
        self, run: Self.K, expected: WorkflowCheckpoint, next_status: Int
    ) raises WorkflowError -> WorkflowHead[Self.K, Self.B]:
        return self._transition_projected[
            NoneType, WorkflowHead[Self.K, Self.B], _head[Self.K, Self.B]
        ](run, expected, next_status, None)

    def transition_snapshot_now(
        self,
        run: Self.K,
        expected: WorkflowCheckpoint,
        next_status: Int,
        memory: PreparedMemory,
    ) raises WorkflowError -> WorkflowSnapshot[Self.K, Self.B]:
        return self._transition_projected[
            PreparedMemory,
            WorkflowSnapshot[Self.K, Self.B],
            _snapshot[Self.K, Self.B],
        ](run, expected, next_status, memory)

    def transition_checked_now(
        self,
        run: Self.K,
        expected: WorkflowCheckpoint,
        expected_outcome: Optional[EncodedWorkflowOutcome[Self.B]],
        next_status: Int,
    ) raises WorkflowError -> WorkflowHead[Self.K, Self.B]:
        return self._transition_projected[
            NoneType, WorkflowHead[Self.K, Self.B], _head[Self.K, Self.B]
        ](run, expected, next_status, None, expected_outcome)

    def transition_snapshot_checked_now(
        self,
        run: Self.K,
        expected: WorkflowCheckpoint,
        expected_outcome: Optional[EncodedWorkflowOutcome[Self.B]],
        next_status: Int,
        memory: PreparedMemory,
    ) raises WorkflowError -> WorkflowSnapshot[Self.K, Self.B]:
        return self._transition_projected[
            PreparedMemory,
            WorkflowSnapshot[Self.K, Self.B],
            _snapshot[Self.K, Self.B],
        ](run, expected, next_status, memory, expected_outcome)

    def _complete_projected[
        C: Movable & Deinitable,
        O: Movable & Deinitable,
        project: def(
            C, _Run[Self.K, Self.B], var WorkflowHead[Self.K, Self.B]
        ) thin raises MemoryError -> O,
    ](
        self, run: Self.K, outcome: EncodedWorkflowOutcome[Self.B], capture: C
    ) raises WorkflowError -> O:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            var index = _journal.find(state[], run)
            if index < 0:
                raise WorkflowError(WorkflowError.MissingRun)
            ref prior = state[].runs.get(index)
            if prior.status == WorkflowStatus.Completed:
                if not prior.outcome or not prior.outcome.value().equals(
                    outcome
                ):
                    raise WorkflowError(WorkflowError.TerminalRun)
                try:
                    return project(capture, prior, prior.head())
                except error:
                    raise WorkflowError.from_memory(error)
            if _journal.terminal(prior.status):
                raise WorkflowError(WorkflowError.TerminalRun)
            if (
                outcome.kind != EncodedWorkflowOutcome[Self.B].Succeeded
                and outcome.kind != EncodedWorkflowOutcome[Self.B].Failed
            ):
                raise WorkflowError(WorkflowError.InvalidTransition)
            var children = _journal.descendants(state[], run)
            for offset in range(len(children)):
                var child = _journal.find(state[], children.get(offset))
                if child < 0 or (
                    state[].runs.get(child).status != WorkflowStatus.Completed
                    and state[].runs.get(child).status
                    != WorkflowStatus.Cancelled
                ):
                    raise WorkflowError(WorkflowError.StateConflict)
            try:
                var wakes = _journal.prepare_parent_wake(state[], run)
                var retained = payload_bytes(
                    state[].capacity,
                    prior.retained_bytes,
                    outcome.payload.byte_length(),
                )
                var stored = outcome.try_clone()
                var head = state[].runs.get(index).head()
                head.status = WorkflowStatus.Completed
                head.outcome = outcome.try_clone()
                head.deadline = None
                head.waiting_on = None
                head.wake_reason = None
                var output = project(capture, state[].runs.get(index), head^)
                ref row = _journal.row(state[], index)
                row.retained_bytes = retained
                row.status = WorkflowStatus.Completed
                row.outcome = stored^
                row.deadline = None
                row.waiting_on = None
                row.wake_reason = None
                _journal.install_parent_wake(state[], wakes^)
                return output^
            except error:
                raise WorkflowError.from_memory(error)

    def complete_now(
        self, run: Self.K, outcome: EncodedWorkflowOutcome[Self.B]
    ) raises WorkflowError -> WorkflowHead[Self.K, Self.B]:
        return self._complete_projected[
            NoneType, WorkflowHead[Self.K, Self.B], _head[Self.K, Self.B]
        ](run, outcome, None)

    def complete_snapshot_now(
        self,
        run: Self.K,
        outcome: EncodedWorkflowOutcome[Self.B],
        memory: PreparedMemory,
    ) raises WorkflowError -> WorkflowSnapshot[Self.K, Self.B]:
        return self._complete_projected[
            PreparedMemory,
            WorkflowSnapshot[Self.K, Self.B],
            _snapshot[Self.K, Self.B],
        ](run, outcome, memory)

    def cancel_now(
        self, run: Self.K, force: Bool = False
    ) raises WorkflowError -> Int:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _journal.cancel(state[], run, force)

    def close(self):
        # Compatibility convenience matching the existing prepared helper.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            state[].closed = True

    def shutdown(
        self, policy: WorkflowShutdownPolicy
    ) -> WorkflowShutdownReport:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].closed:
                return WorkflowShutdownReport(True, 0, 0)
            state[].closed = True
            var abandoned = UInt(0)
            var interrupted = UInt(0)
            for index in range(len(state[].runs)):
                ref row = _journal.row(state[], index)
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
            return WorkflowShutdownReport(False, abandoned, interrupted)

    def inspect_activity_now(
        self, run: Self.K, identity: Self.K, attempt: Int
    ) raises WorkflowError -> Optional[RecordedActivity[Self.K, Self.B]]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _observation.inspect_activity(
                state[], run, identity, attempt
            )

    def record_activity_now(
        self, run: Self.K, record: RecordedActivity[Self.K, Self.B]
    ) raises WorkflowError -> RecordedActivity[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _observation.record_activity(state[], run, record)

    def inspect_signal_now(
        self, run: Self.K, identity: Self.K, version: Int
    ) raises WorkflowError -> Optional[RecordedSignal[Self.K, Self.B]]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _observation.inspect_signal(state[], run, identity, version)

    def deliver_signal_now(
        self, run: Self.K, signal: RecordedSignal[Self.K, Self.B]
    ) raises WorkflowError -> RecordedSignal[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _observation.deliver_signal(state[], run, signal)

    def wait_signal_now(
        self, run: Self.K, identity: Self.K, version: Int
    ) raises WorkflowError -> Optional[RecordedSignal[Self.K, Self.B]]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _observation.wait_signal(state[], run, identity, version)

    def read_snapshot_now(
        self, run: Self.K, memory: PreparedMemory
    ) raises WorkflowError -> Optional[WorkflowSnapshot[Self.K, Self.B]]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _observation.snapshot(state[], run, memory)

    def inspect_snapshot_now(
        self, run: Self.K, memory: PreparedMemory
    ) raises WorkflowError -> Optional[WorkflowSnapshot[Self.K, Self.B]]:
        return self.read_snapshot_now(run, memory)

    def resume_now(
        self,
        run: Self.K,
        checkpoint: Optional[WorkflowCheckpoint],
        memory: PreparedMemory,
    ) raises WorkflowError -> Optional[WorkflowSnapshot[Self.K, Self.B]]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var index = _journal.find(state[], run)
            if index < 0:
                return None
            ref record = _journal.row(state[], index)
            if record.status == WorkflowStatus.Suspended or (
                record.status == WorkflowStatus.Running and checkpoint
            ):
                if state[].closed:
                    raise WorkflowError(WorkflowError.EngineShutdown)
                var expected = (
                    checkpoint.value() if checkpoint else WorkflowCheckpoint(
                        record.status, record.execution
                    )
                )
                return Optional[WorkflowSnapshot[Self.K, Self.B]](
                    value=Self._transition_record_projected[
                        PreparedMemory,
                        WorkflowSnapshot[Self.K, Self.B],
                        _snapshot[Self.K, Self.B],
                    ](record, expected, WorkflowStatus.Ready, memory)
                )
            try:
                return Optional[WorkflowSnapshot[Self.K, Self.B]](
                    value=_observation.memory_run_snapshot(record, memory)
                )
            except error:
                raise WorkflowError.from_memory(error)

    def link_child_now(
        self, run: Self.K, child: RecordedChild[Self.K, Self.B]
    ) raises WorkflowError -> RecordedChild[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _journal.link_child(state[], run, child)

    def wait_child_now(
        self, run: Self.K, child: Self.K
    ) raises WorkflowError -> ChildWait[ChildTerminal[Self.B]]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _journal.wait_child(state[], run, child)

    def register_compensation_now(
        self, run: Self.K, identity: Self.K, order: Int
    ) raises WorkflowError -> RecordedCompensation[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _journal.register_compensation(state[], run, identity, order)

    def finish_compensation_now(
        self,
        run: Self.K,
        identity: Self.K,
        outcome: EncodedWorkflowOutcome[Self.B],
    ) raises WorkflowError -> RecordedCompensation[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _journal.finish_compensation(state[], run, identity, outcome)

    def pending_compensations_now(
        self, run: Self.K, memory: PreparedMemory
    ) raises WorkflowError -> PreparedValues[
        RecordedCompensation[Self.K, Self.B]
    ]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _journal.pending_compensations(state[], run, memory)

    def inspect_race_now(
        self, run: Self.K, identity: Self.K
    ) raises WorkflowError -> Optional[RecordedRace[Self.K]]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _journal.inspect_race(state[], run, identity)

    def record_race_now(
        self, run: Self.K, race: RecordedRace[Self.K]
    ) raises WorkflowError -> RecordedRace[Self.K]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _journal.record_race(state[], run, race)

    def wait_deadline_now(
        self, run: Self.K, deadline: RecordedDeadline[Self.K], now: UtcMillis
    ) raises WorkflowError -> DeadlineWait:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _observation.wait_deadline(state[], run, deadline, now)

    def set_deadline_now(
        self,
        run: Self.K,
        deadline: RecordedDeadline[Self.K],
        memory: PreparedMemory,
    ) raises WorkflowError -> WorkflowSnapshot[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _observation.set_deadline(state[], run, deadline, memory)

    def clear_deadline_now(
        self,
        run: Self.K,
        expected: RecordedDeadline[Self.K],
        memory: PreparedMemory,
    ) raises WorkflowError -> DeadlineClear[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _observation.clear_deadline(state[], run, expected, memory)

    def wake_deadline_now(
        self,
        run: Self.K,
        expected: RecordedDeadline[Self.K],
        now: UtcMillis,
        memory: PreparedMemory,
    ) raises WorkflowError -> DeadlineWake[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _observation.wake_deadline(
                state[], run, expected, now, memory
            )

    def wake_due_now(
        self, now: UtcMillis, memory: PreparedMemory
    ) raises WorkflowError -> PreparedValues[Self.K]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _observation.wake_due(state[], now, memory)


def _head[
    K: EncodedValue, B: EncodedValue
](
    unused: NoneType, record: _Run[K, B], var head: WorkflowHead[K, B]
) raises MemoryError -> WorkflowHead[K, B]:
    return head^


def _snapshot[
    K: EncodedValue, B: EncodedValue
](
    memory: PreparedMemory, record: _Run[K, B], var head: WorkflowHead[K, B]
) raises MemoryError -> WorkflowSnapshot[K, B]:
    var output = _observation.memory_run_snapshot(record, memory)
    output.header = head^
    return output^


from ..types import StoredWorkflowWakeReason as WorkflowWakeReason

from ..journal.child_values import ChildWait, ChildTerminal
from ...memory.buffer import PreparedValues
