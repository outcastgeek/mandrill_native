"""R-backed bounded volatile workflow registration, fencing and replay history."""
from ..time.duration import UtcMillis
from std.utils import Variant
from std.builtin.rebind import rebind_var
from ..core.identity import _ErasedIdentity
from .snapshot import WorkflowSnapshot as TypedWorkflowSnapshot
from .typed import WorkflowRegistration as TypedWorkflowRegistration
from ..memory.buffer import PreparedValues
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from .types import (
    WorkflowStoredValue,
    WorkflowError,
    StoredWorkflowStatus as WorkflowStatus,
    StoredWorkflowCheckpoint as WorkflowCheckpoint,
    StoredWorkflowHandle as WorkflowHandle,
    StoredWorkflowRegistration as WorkflowRegistration,
    StoredWorkflowHead as WorkflowHead,
    EncodedWorkflowOutcome,
    StoredRecordedActivity as RecordedActivity,
    WorkflowEngine,
    StoredRecordedDeadline as RecordedDeadline,
    DeadlineWait,
    StoredDeadlineWake as DeadlineWake,
    StoredDeadlineClear as DeadlineClear,
    StoredWorkflowWait as WorkflowWait,
    StoredWorkflowWakeReason as WorkflowWakeReason,
    StoredRecordedSignal as RecordedSignal,
    StoredRecordedChild as RecordedChild,
    StoredRecordedCompensation as RecordedCompensation,
    StoredRecordedRace as RecordedRace,
    CancellationOutcome,
)


from .journal.state import _Run, _State
from .journal.snapshot_operations import (
    head as _project_head,
    snapshot as _project_snapshot,
    require_completed_descendants as _require_completed_descendants,
)
from .journal.shutdown import WorkflowShutdownPolicy, WorkflowShutdownReport
from .history import StoredWorkflowSnapshot as WorkflowSnapshot, snapshot_record
from .journal.children import (
    link as _link_child,
    wait as _wait_child,
    cancel as _cancel,
    prepare_parent_wake as _prepare_parent_wake,
    install_parent_wake as _install_parent_wake,
)
from .journal.child_values import ChildWait, ChildTerminal
from .journal.compensation import (
    register_compensation_now as _register_compensation,
    finish_compensation_now as _finish_compensation,
)


def _check_bytes(length: Int, limit: Int) raises WorkflowError:
    if length < 0 or length > limit:
        raise WorkflowError.from_memory(
            MemoryError(MemoryError.ValueTooLarge, length, limit)
        )


def _terminal(status: Int) -> Bool:
    return (
        status == WorkflowStatus.Completed
        or status == WorkflowStatus.Cancelled
        or status == WorkflowStatus.Abandoned
    )


struct PreparedWorkflowEngine[
    K: WorkflowStoredValue,
    B: WorkflowStoredValue,
    definition_capacity: Int,
    runs: Int,
    history: Int,
](UnsafeAuditedCapture, WorkflowEngine):
    """A volatile journal; all resident records live in one admitted state slot.

    Cloned handles serialize changes with the same lock. Retained bytes keep
    their original prepared owners; no process-loss durability is asserted.
    """

    comptime Error = WorkflowError
    comptime Key = Self.K
    comptime Bytes = Self.B
    var _state: SharedSlot[
        _State[
            Self.K, Self.B, Self.definition_capacity, Self.runs, Self.history
        ]
    ]

    def __init__(
        out self,
        *,
        var unsafe_state: SharedSlot[
            _State[
                Self.K,
                Self.B,
                Self.definition_capacity,
                Self.runs,
                Self.history,
            ]
        ],
    ):
        self._state = unsafe_state^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: only prepare installs a fully initialized locked state owner.
        require_owned_capture[Self.K]()
        require_owned_capture[Self.B]()

    @staticmethod
    def prepare(
        memory: PreparedMemory,
        identity_limit: Int,
        payload_limit: Int,
        run_limit: Int,
    ) raises MemoryError -> Self:
        comptime assert (
            Self.definition_capacity > 0 and Self.runs > 0 and Self.history > 0
        ), "workflow capacities must be positive"
        if identity_limit <= 0 or payload_limit < 0 or run_limit < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        var slot = memory.reserve[
            _State[
                Self.K,
                Self.B,
                Self.definition_capacity,
                Self.runs,
                Self.history,
            ]
        ]()
        return Self(
            unsafe_state=slot
            ^.initialize(
                _State[
                    Self.K,
                    Self.B,
                    Self.definition_capacity,
                    Self.runs,
                    Self.history,
                ](identity_limit, payload_limit, run_limit)
            ).share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_state=self._state.try_clone())

    def register_now(
        self, registration: WorkflowRegistration[Self.K, Self.B]
    ) raises WorkflowError:
        # SAFETY: this owner retains state and every mutation holds its gate.
        var state = self._state._unsafe_mut_pointer()
        var lock = BlockingScopedLock(Pointer(to=state[].gate))
        with lock:
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            if (
                registration.version <= 0
                or registration.identity.byte_length() == 0
            ):
                raise WorkflowError(WorkflowError.InvalidIdentity)
            _check_bytes(
                registration.identity.byte_length(), state[].identity_limit
            )
            _check_bytes(
                registration.compatibility.byte_length(), state[].payload_limit
            )
            var vacant = -1
            for index in range(Self.definition_capacity):
                if case .some(ref prior) = state[].definitions_table[index]:
                    if (
                        prior.version == registration.version
                        and prior.identity.equals(registration.identity)
                    ):
                        if not prior.compatibility.equals(
                            registration.compatibility
                        ):
                            raise WorkflowError(
                                WorkflowError.DefinitionConflict
                            )
                        return
                elif vacant < 0:
                    vacant = index
            if vacant < 0:
                raise WorkflowError.from_memory(MemoryError(MemoryError.NoSlot))
            try:
                var owned = WorkflowRegistration[Self.K, Self.B](
                    registration.identity.try_clone(),
                    registration.version,
                    registration.compatibility.try_clone(),
                )
                state[].definitions_table[vacant] = owned^
            except error:
                raise WorkflowError.from_memory(error)

    def start_now(
        self, handle: WorkflowHandle[Self.K], input: Self.B
    ) raises WorkflowError -> WorkflowHead[Self.K, Self.B]:
        return self._start_projected[
            NoneType,
            WorkflowHead[Self.K, Self.B],
            _project_head[Self.K, Self.B, Self.history],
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
            _project_snapshot[Self.K, Self.B, Self.history],
        ](handle, input, memory)

    def _start_projected[
        C: Movable & Deinitable,
        O: Movable & Deinitable,
        project: def(
            C,
            _Run[Self.K, Self.B, Self.history],
            var WorkflowHead[Self.K, Self.B],
        ) thin raises MemoryError -> O,
    ](
        self, handle: WorkflowHandle[Self.K], input: Self.B, capture: C
    ) raises WorkflowError -> O:
        # SAFETY: the retained state is exclusively borrowed under its gate.
        var state = self._state._unsafe_mut_pointer()
        var lock = BlockingScopedLock(Pointer(to=state[].gate))
        with lock:
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            if (
                handle.run.byte_length() == 0
                or handle.definition.byte_length() == 0
                or handle.version <= 0
                or handle.version > Int(UInt32.max)
            ):
                raise WorkflowError(WorkflowError.InvalidIdentity)
            _check_bytes(handle.run.byte_length(), state[].identity_limit)
            _check_bytes(
                handle.definition.byte_length(), state[].identity_limit
            )
            _check_bytes(input.byte_length(), state[].payload_limit)
            _check_bytes(input.byte_length(), state[].run_limit)
            var definition = -1
            for index in range(Self.definition_capacity):
                if case .some(ref registration) = state[].definitions_table[
                    index
                ]:
                    if (
                        registration.version == handle.version
                        and registration.identity.equals(handle.definition)
                    ):
                        definition = index
                        break
            if definition < 0:
                raise WorkflowError(WorkflowError.DefinitionMismatch)
            ref registered = state[].definitions_table[definition].value()
            var vacant = -1
            for index in range(Self.runs):
                if case .some(ref prior) = state[].run_table[index]:
                    if prior.handle.run.equals(handle.run):
                        if (
                            not prior.handle.equals(handle)
                            or not prior.input.equals(input)
                            or not prior.compatibility.equals(
                                registered.compatibility
                            )
                        ):
                            raise WorkflowError(WorkflowError.RunConflict)
                        try:
                            return project(capture, prior, prior.head())
                        except error:
                            raise WorkflowError.from_memory(error)
                elif vacant < 0:
                    vacant = index
            if vacant < 0:
                raise WorkflowError.from_memory(MemoryError(MemoryError.NoSlot))
            try:
                var record = _Run[Self.K, Self.B, Self.history](
                    handle.try_clone(),
                    input.try_clone(),
                    registered.compatibility.try_clone(),
                    WorkflowStatus.Ready,
                    0,
                    0,
                    input.byte_length(),
                    Array[
                        Optional[RecordedActivity[Self.K, Self.B]], Self.history
                    ](),
                    None,
                )
                var output = project(capture, record, record.head())
                state[].run_table[vacant] = record^
                return output^
            except error:
                raise WorkflowError.from_memory(error)

    def inspect_now(
        self, run: Self.K
    ) raises WorkflowError -> Optional[WorkflowHead[Self.K, Self.B]]:
        # SAFETY: lock protects the retained shared state.
        var state = self._state._unsafe_mut_pointer()
        var lock = BlockingScopedLock(Pointer(to=state[].gate))
        with lock:
            for index in range(Self.runs):
                if case .some(ref record) = state[].run_table[index]:
                    if record.handle.run.equals(run):
                        try:
                            return record.head()
                        except error:
                            raise WorkflowError.from_memory(error)
            return None

    def transition_now(
        self, run: Self.K, expected: WorkflowCheckpoint, next_status: Int
    ) raises WorkflowError -> WorkflowHead[Self.K, Self.B]:
        return self._transition_projected[
            NoneType,
            WorkflowHead[Self.K, Self.B],
            _project_head[Self.K, Self.B, Self.history],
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
            _project_snapshot[Self.K, Self.B, Self.history],
        ](run, expected, next_status, memory)

    def transition_checked_now(
        self,
        run: Self.K,
        expected: WorkflowCheckpoint,
        expected_outcome: Optional[EncodedWorkflowOutcome[Self.B]],
        next_status: Int,
    ) raises WorkflowError -> WorkflowHead[Self.K, Self.B]:
        return self._transition_projected[
            NoneType,
            WorkflowHead[Self.K, Self.B],
            _project_head[Self.K, Self.B, Self.history],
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
            _project_snapshot[Self.K, Self.B, Self.history],
        ](run, expected, next_status, memory, expected_outcome)

    def _transition_projected[
        C: Movable & Deinitable,
        O: Movable & Deinitable,
        project: def(
            C,
            _Run[Self.K, Self.B, Self.history],
            var WorkflowHead[Self.K, Self.B],
        ) thin raises MemoryError -> O,
    ](
        self,
        run: Self.K,
        expected: WorkflowCheckpoint,
        next_status: Int,
        capture: C,
        expected_outcome: Optional[EncodedWorkflowOutcome[Self.B]] = None,
    ) raises WorkflowError -> O:
        # SAFETY: lock protects the retained shared state and fenced write.
        var state = self._state._unsafe_mut_pointer()
        var lock = BlockingScopedLock(Pointer(to=state[].gate))
        with lock:
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            for index in range(Self.runs):
                if case .some(ref record) = state[].run_table[index]:
                    if not record.handle.run.equals(run):
                        continue
                    return Self._transition_record_projected[C, O, project](
                        record, expected, next_status, capture, expected_outcome
                    )
            raise WorkflowError(WorkflowError.MissingRun)

    @staticmethod
    def _transition_record_projected[
        C: Movable & Deinitable,
        O: Movable & Deinitable,
        project: def(
            C,
            _Run[Self.K, Self.B, Self.history],
            var WorkflowHead[Self.K, Self.B],
        ) thin raises MemoryError -> O,
    ](
        mut record: _Run[Self.K, Self.B, Self.history],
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
        # Public checkpoints retain the Completed payload as well as its tag.
        # Compare it under the same gate, before terminal-state rejection.
        if expected_outcome:
            if not record.outcome:
                raise WorkflowError(WorkflowError.StateConflict)
            if not record.outcome.value().equals(expected_outcome.value()):
                raise WorkflowError(WorkflowError.StateConflict)
        if _terminal(record.status):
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
            var header = record.head()
            header.status = next_status
            header.execution += UInt64(next_status == WorkflowStatus.Running)
            if next_status == WorkflowStatus.Running:
                header.wake_reason = None
            elif next_status == WorkflowStatus.Ready:
                header.waiting_on = None
                if expected.status == WorkflowStatus.Suspended:
                    header.wake_reason = WorkflowWakeReason[Self.K](
                        3, None, 0, 0
                    )
            var output = project(capture, record, header^)
            # All output aliases/buffers exist before the fenced write.
            record.status = next_status
            record.execution += UInt64(next_status == WorkflowStatus.Running)
            if next_status == WorkflowStatus.Running:
                record.wake_reason = None
            elif next_status == WorkflowStatus.Ready:
                record.waiting_on = None
                if expected.status == WorkflowStatus.Suspended:
                    record.wake_reason = WorkflowWakeReason[Self.K](
                        3, None, 0, 0
                    )
            return output^
        except error:
            raise WorkflowError.from_memory(error)

    def resume_now(
        self,
        run: Self.K,
        checkpoint: Optional[WorkflowCheckpoint],
        memory: PreparedMemory,
    ) raises WorkflowError -> Optional[WorkflowSnapshot[Self.K, Self.B]]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            for index in range(Self.runs):
                if case .some(ref record) = state[].run_table[index]:
                    if not record.handle.run.equals(run):
                        continue
                    if record.status == WorkflowStatus.Suspended or (
                        record.status == WorkflowStatus.Running and checkpoint
                    ):
                        if state[].closed:
                            raise WorkflowError(WorkflowError.EngineShutdown)
                        var expected = checkpoint.value() if checkpoint else WorkflowCheckpoint(
                            record.status, record.execution
                        )
                        return Self._transition_record_projected[
                            PreparedMemory,
                            WorkflowSnapshot[Self.K, Self.B],
                            _project_snapshot[Self.K, Self.B, Self.history],
                        ](record, expected, WorkflowStatus.Ready, memory)
                    try:
                        return snapshot_record(record, memory)
                    except error:
                        raise WorkflowError.from_memory(error)
        return None

    def pending_compensations_now(
        self, run: Self.K, memory: PreparedMemory
    ) raises WorkflowError -> PreparedValues[
        RecordedCompensation[Self.K, Self.B]
    ]:
        from .journal.compensation_pending import pending

        var output: PreparedValues[RecordedCompensation[Self.K, Self.B]]
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            output = pending(state[], run, memory)
        return output^

    def inspect_activity_now(
        self, run: Self.K, identity: Self.K, attempt: Int
    ) raises WorkflowError -> Optional[RecordedActivity[Self.K, Self.B]]:
        # SAFETY: lock protects the retained replay history.
        var state = self._state._unsafe_mut_pointer()
        var lock = BlockingScopedLock(Pointer(to=state[].gate))
        with lock:
            for index in range(Self.runs):
                if case .some(ref record) = state[].run_table[index]:
                    if record.handle.run.equals(run):
                        for offset in range(Self.history):
                            if case .some(ref activity) = record.activities[
                                offset
                            ]:
                                if (
                                    activity.attempt == attempt
                                    and activity.identity.equals(identity)
                                ):
                                    try:
                                        return activity.try_clone()
                                    except error:
                                        raise WorkflowError.from_memory(error)
                        return None
            raise WorkflowError(WorkflowError.MissingRun)

    def record_activity_now(
        self, run: Self.K, activity: RecordedActivity[Self.K, Self.B]
    ) raises WorkflowError -> RecordedActivity[Self.K, Self.B]:
        # SAFETY: lock covers compare, bounded admission and history publication.
        var state = self._state._unsafe_mut_pointer()
        var lock = BlockingScopedLock(Pointer(to=state[].gate))
        with lock:
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            if (
                activity.attempt <= 0
                or activity.attempt > Int(UInt32.max)
                or activity.identity.byte_length() == 0
            ):
                raise WorkflowError(WorkflowError.InvalidIdentity)
            if (
                activity.outcome.kind
                != EncodedWorkflowOutcome[Self.B].Succeeded
                and activity.outcome.kind
                != EncodedWorkflowOutcome[Self.B].Failed
            ):
                raise WorkflowError(WorkflowError.InvalidTransition)
            for index in range(Self.runs):
                if case .some(ref record) = state[].run_table[index]:
                    if not record.handle.run.equals(run):
                        continue
                    var vacant = -1
                    for offset in range(Self.history):
                        if case .some(ref prior) = record.activities[offset]:
                            if prior.identity.equals(activity.identity):
                                if prior.attempt == activity.attempt:
                                    if not prior.encoded_input.equals(
                                        activity.encoded_input
                                    ) or not prior.outcome.equals(
                                        activity.outcome
                                    ):
                                        raise WorkflowError(
                                            WorkflowError.ActivityConflict
                                        )
                                    try:
                                        return prior.try_clone()
                                    except error:
                                        raise WorkflowError.from_memory(error)
                                if prior.attempt > activity.attempt:
                                    raise WorkflowError(
                                        WorkflowError.ActivityAttemptConflict
                                    )
                        elif vacant < 0:
                            vacant = offset
                    if _terminal(record.status):
                        raise WorkflowError(WorkflowError.TerminalRun)
                    if vacant < 0:
                        raise WorkflowError.from_memory(
                            MemoryError(MemoryError.NoSlot)
                        )
                    _check_bytes(
                        activity.identity.byte_length(), state[].identity_limit
                    )
                    _check_bytes(
                        activity.encoded_input.byte_length(),
                        state[].payload_limit,
                    )
                    _check_bytes(
                        activity.outcome.payload.byte_length(),
                        state[].payload_limit,
                    )
                    if (
                        activity.encoded_input.byte_length()
                        > Int.max - activity.outcome.payload.byte_length()
                    ):
                        raise WorkflowError.from_memory(
                            MemoryError(MemoryError.ArithmeticOverflow)
                        )
                    var charge = (
                        activity.encoded_input.byte_length()
                        + activity.outcome.payload.byte_length()
                    )
                    if record.retained_bytes > state[].run_limit - charge:
                        raise WorkflowError.from_memory(
                            MemoryError(MemoryError.ValueTooLarge)
                        )
                    if record.revision == UInt64.max:
                        raise WorkflowError.from_memory(
                            MemoryError(MemoryError.ArithmeticOverflow)
                        )
                    try:
                        var installed = activity.try_clone()
                        var output = activity.try_clone()
                        record.activities[vacant] = installed^
                        record.retained_bytes += charge
                        record.revision += 1
                        return output^
                    except error:
                        raise WorkflowError.from_memory(error)
            raise WorkflowError(WorkflowError.MissingRun)

    def complete_now(
        self, run: Self.K, outcome: EncodedWorkflowOutcome[Self.B]
    ) raises WorkflowError -> WorkflowHead[Self.K, Self.B]:
        return self._complete_projected[
            NoneType,
            WorkflowHead[Self.K, Self.B],
            _project_head[Self.K, Self.B, Self.history],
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
            _project_snapshot[Self.K, Self.B, Self.history],
        ](run, outcome, memory)

    def _complete_projected[
        C: Movable & Deinitable,
        O: Movable & Deinitable,
        project: def(
            C,
            _Run[Self.K, Self.B, Self.history],
            var WorkflowHead[Self.K, Self.B],
        ) thin raises MemoryError -> O,
    ](
        self, run: Self.K, outcome: EncodedWorkflowOutcome[Self.B], capture: C
    ) raises WorkflowError -> O:
        # SAFETY: outcome publication and terminal checks share the state gate.
        var state = self._state._unsafe_mut_pointer()
        var lock = BlockingScopedLock(Pointer(to=state[].gate))
        with lock:
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            if (
                outcome.kind != EncodedWorkflowOutcome[Self.B].Succeeded
                and outcome.kind != EncodedWorkflowOutcome[Self.B].Failed
            ):
                raise WorkflowError(WorkflowError.InvalidTransition)
            for index in range(Self.runs):
                if case .some(ref record) = state[].run_table[index]:
                    if not record.handle.run.equals(run):
                        continue
                    if record.status == WorkflowStatus.Completed:
                        if record.outcome.value().equals(outcome):
                            try:
                                return project(capture, record, record.head())
                            except error:
                                raise WorkflowError.from_memory(error)
                        raise WorkflowError(WorkflowError.TerminalRun)
                    if _terminal(record.status):
                        raise WorkflowError(WorkflowError.TerminalRun)
                    _require_completed_descendants(state[], run)
                    _check_bytes(
                        outcome.payload.byte_length(), state[].payload_limit
                    )
                    if (
                        record.retained_bytes
                        > state[].run_limit - outcome.payload.byte_length()
                    ):
                        raise WorkflowError.from_memory(
                            MemoryError(MemoryError.ValueTooLarge)
                        )
                    try:
                        var wakes = _prepare_parent_wake(state[], run)
                        var installed = outcome.try_clone()
                        var published = outcome.try_clone()
                        var header = record.head()
                        header.status = WorkflowStatus.Completed
                        header.outcome = published^
                        header.waiting_on = None
                        header.wake_reason = None
                        header.deadline = None
                        var output = project(capture, record, header^)
                        record.outcome = installed^
                        record.status = WorkflowStatus.Completed
                        record.waiting_on = None
                        record.wake_reason = None
                        record.deadline = None
                        record.retained_bytes += outcome.payload.byte_length()
                        _install_parent_wake(state[], wakes^)
                        return output^
                    except error:
                        raise WorkflowError.from_memory(error)
            raise WorkflowError(WorkflowError.MissingRun)

    def inspect_signal_now(
        self, run: Self.K, identity: Self.K, version: Int
    ) raises WorkflowError -> Optional[RecordedSignal[Self.K, Self.B]]:
        # SAFETY: immutable history lookup retains output owners under the gate.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            for index in range(Self.runs):
                if case .some(ref record) = state[].run_table[index]:
                    if not record.handle.run.equals(run):
                        continue
                    if record.handle.version != version:
                        raise WorkflowError(WorkflowError.DefinitionMismatch)
                    for offset in range(Self.history):
                        if case .some(ref signal) = record.signals[offset]:
                            if signal.identity.equals(identity):
                                try:
                                    return signal.try_clone()
                                except error:
                                    raise WorkflowError.from_memory(error)
                    return None
            raise WorkflowError(WorkflowError.MissingRun)

    def deliver_signal_now(
        self, run: Self.K, signal: RecordedSignal[Self.K, Self.B]
    ) raises WorkflowError -> RecordedSignal[Self.K, Self.B]:
        # SAFETY: comparison, bounded staging and wake publication are atomic.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            for index in range(Self.runs):
                if case .some(ref record) = state[].run_table[index]:
                    if not record.handle.run.equals(run):
                        continue
                    if record.handle.version != signal.version:
                        raise WorkflowError(WorkflowError.DefinitionMismatch)
                    var vacant = -1
                    for offset in range(Self.history):
                        if case .some(ref prior) = record.signals[offset]:
                            if prior.identity.equals(signal.identity):
                                if not prior.payload.equals(signal.payload):
                                    raise WorkflowError(
                                        WorkflowError.SignalConflict
                                    )
                                try:
                                    return prior.try_clone()
                                except error:
                                    raise WorkflowError.from_memory(error)
                        elif vacant < 0:
                            vacant = offset
                    if _terminal(record.status):
                        raise WorkflowError(WorkflowError.TerminalRun)
                    if vacant < 0:
                        raise WorkflowError.from_memory(
                            MemoryError(MemoryError.NoSlot)
                        )
                    _check_bytes(
                        signal.identity.byte_length(), state[].identity_limit
                    )
                    _check_bytes(
                        signal.payload.byte_length(), state[].payload_limit
                    )
                    if (
                        record.retained_bytes
                        > state[].run_limit - signal.payload.byte_length()
                    ):
                        raise WorkflowError.from_memory(
                            MemoryError(MemoryError.ValueTooLarge)
                        )
                    if record.revision == UInt64.max:
                        raise WorkflowError.from_memory(
                            MemoryError(MemoryError.ArithmeticOverflow)
                        )
                    var wake = False
                    if case .some(ref waiting) = record.waiting_on:
                        wake = (
                            record.status == WorkflowStatus.Suspended
                            and waiting.kind == 0
                            and waiting.version == signal.version
                            and waiting.identity.equals(signal.identity)
                        )
                    try:
                        var installed = signal.try_clone()
                        var output = signal.try_clone()
                        var reason: Optional[WorkflowWakeReason[Self.K]] = None
                        if wake:
                            reason = WorkflowWakeReason[Self.K](
                                0,
                                signal.identity.try_clone(),
                                signal.version,
                                0,
                            )
                        record.signals[vacant] = installed^
                        record.retained_bytes += signal.payload.byte_length()
                        record.revision += 1
                        if wake:
                            record.status = WorkflowStatus.Ready
                            record.waiting_on = None
                            record.wake_reason = reason^
                        return output^
                    except error:
                        raise WorkflowError.from_memory(error)
            raise WorkflowError(WorkflowError.MissingRun)

    def wait_signal_now(
        self, run: Self.K, identity: Self.K, version: Int
    ) raises WorkflowError -> Optional[RecordedSignal[Self.K, Self.B]]:
        # SAFETY: ready check and durable logical wait publication share a gate.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            for index in range(Self.runs):
                if case .some(ref record) = state[].run_table[index]:
                    if not record.handle.run.equals(run):
                        continue
                    if record.handle.version != version:
                        raise WorkflowError(WorkflowError.DefinitionMismatch)
                    for offset in range(Self.history):
                        if case .some(ref signal) = record.signals[offset]:
                            if signal.identity.equals(identity):
                                var wake = False
                                if case .some(ref waiting) = record.waiting_on:
                                    wake = (
                                        record.status
                                        == WorkflowStatus.Suspended
                                        and waiting.kind == 0
                                        and waiting.version == version
                                        and waiting.identity.equals(identity)
                                    )
                                try:
                                    var output = signal.try_clone()
                                    var reason: Optional[
                                        WorkflowWakeReason[Self.K]
                                    ] = None
                                    if wake:
                                        reason = WorkflowWakeReason[Self.K](
                                            0, identity.try_clone(), version, 0
                                        )
                                    if wake:
                                        record.status = WorkflowStatus.Ready
                                        record.waiting_on = None
                                        record.wake_reason = reason^
                                    return output^
                                except error:
                                    raise WorkflowError.from_memory(error)
                    if _terminal(record.status):
                        raise WorkflowError(WorkflowError.TerminalRun)
                    _check_bytes(identity.byte_length(), state[].identity_limit)
                    try:
                        var waiting = WorkflowWait[Self.K](
                            0, identity.try_clone(), version, 0
                        )
                        record.status = WorkflowStatus.Suspended
                        record.waiting_on = waiting^
                        record.wake_reason = None
                    except error:
                        raise WorkflowError.from_memory(error)
                    return None
            raise WorkflowError(WorkflowError.MissingRun)

    def wait_deadline_now(
        self, run: Self.K, deadline: RecordedDeadline[Self.K], now: UtcMillis
    ) raises WorkflowError -> DeadlineWait:
        # SAFETY: all owners are staged before one locked deadline/wait update.
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            for index in range(Self.runs):
                if case .some(ref record) = state[].run_table[index]:
                    if not record.handle.run.equals(run):
                        continue
                    if _terminal(record.status):
                        raise WorkflowError(WorkflowError.TerminalRun)
                    _check_bytes(
                        deadline.identity.byte_length(), state[].identity_limit
                    )
                    var due = deadline.at.value() <= now.value()
                    try:
                        var retained = deadline.try_clone()
                        var waiting: Optional[WorkflowWait[Self.K]] = None
                        var reason: Optional[WorkflowWakeReason[Self.K]] = None
                        if due:
                            reason = WorkflowWakeReason[Self.K](
                                1,
                                deadline.identity.try_clone(),
                                0,
                                Int(deadline.at.value()),
                            )
                        else:
                            waiting = WorkflowWait[Self.K](
                                1,
                                deadline.identity.try_clone(),
                                0,
                                Int(deadline.at.value()),
                            )
                        record.deadline = retained^
                        record.waiting_on = waiting^
                        record.wake_reason = reason^
                        if due:
                            if record.status == WorkflowStatus.Suspended:
                                record.status = WorkflowStatus.Ready
                            return DeadlineWait.due()
                        record.status = WorkflowStatus.Suspended
                        return DeadlineWait.waiting()
                    except error:
                        raise WorkflowError.from_memory(error)
            raise WorkflowError(WorkflowError.MissingRun)

    def link_child_now(
        self, run: Self.K, child: RecordedChild[Self.K, Self.B]
    ) raises WorkflowError -> RecordedChild[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _link_child(state[], run, child)

    def wait_child_now(
        self, run: Self.K, child: Self.K
    ) raises WorkflowError -> ChildWait[ChildTerminal[Self.B]]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _wait_child(state[], run, child)

    def register_compensation_now(
        self, run: Self.K, identity: Self.K, order: Int
    ) raises WorkflowError -> RecordedCompensation[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _register_compensation(state[], run, identity, order)

    def finish_compensation_now(
        self,
        run: Self.K,
        identity: Self.K,
        outcome: EncodedWorkflowOutcome[Self.B],
    ) raises WorkflowError -> RecordedCompensation[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _finish_compensation(state[], run, identity, outcome)

    def set_deadline_now(
        self,
        run: Self.K,
        deadline: RecordedDeadline[Self.K],
        memory: PreparedMemory,
    ) raises WorkflowError -> WorkflowSnapshot[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            for index in range(Self.runs):
                if case .some(ref record) = state[].run_table[index]:
                    if not record.handle.run.equals(run):
                        continue
                    if _terminal(record.status):
                        raise WorkflowError(WorkflowError.TerminalRun)
                    _check_bytes(
                        deadline.identity.byte_length(), state[].identity_limit
                    )
                    try:
                        var retained = deadline.try_clone()
                        var output = snapshot_record(record, memory)
                        output.header.deadline = deadline.try_clone()
                        var waiting: Optional[WorkflowWait[Self.K]] = None
                        var replace_wait = (
                            record.status == WorkflowStatus.Suspended
                            and Bool(record.waiting_on)
                            and record.waiting_on.value().kind
                            == WorkflowWait[Self.K].Deadline
                        )
                        if replace_wait:
                            waiting = WorkflowWait[Self.K](
                                WorkflowWait[Self.K].Deadline,
                                deadline.identity.try_clone(),
                                0,
                                Int(deadline.at.value()),
                            )
                            output.header.waiting_on = (
                                waiting.value().try_clone()
                            )
                        record.deadline = retained^
                        if replace_wait:
                            record.waiting_on = waiting^
                        return output^
                    except error:
                        raise WorkflowError.from_memory(error)
            raise WorkflowError(WorkflowError.MissingRun)

    def clear_deadline_now(
        self,
        run: Self.K,
        expected: RecordedDeadline[Self.K],
        memory: PreparedMemory,
    ) raises WorkflowError -> DeadlineClear[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            for index in range(Self.runs):
                if case .some(ref record) = state[].run_table[index]:
                    if not record.handle.run.equals(run):
                        continue
                    if _terminal(record.status):
                        raise WorkflowError(WorkflowError.TerminalRun)
                    var matches = (
                        Bool(record.deadline)
                        and record.deadline.value().identity.equals(
                            expected.identity
                        )
                        and record.deadline.value().at.value()
                        == expected.at.value()
                    )
                    try:
                        var output = snapshot_record(record, memory)
                        if not matches:
                            return DeadlineClear(False, output^)
                        var waiting = (
                            Bool(record.waiting_on)
                            and record.waiting_on.value().kind
                            == WorkflowWait[Self.K].Deadline
                            and record.waiting_on.value().identity.equals(
                                expected.identity
                            )
                            and record.waiting_on.value().at
                            == Int(expected.at.value())
                        )
                        output.header.deadline = None
                        if waiting:
                            output.header.waiting_on = None
                            output.header.status = WorkflowStatus.Ready
                            output.header.wake_reason = WorkflowWakeReason[
                                Self.K
                            ](WorkflowWakeReason[Self.K].Manual, None, 0, 0)
                        record.deadline = None
                        if waiting:
                            record.waiting_on = None
                            record.status = WorkflowStatus.Ready
                            record.wake_reason = WorkflowWakeReason[Self.K](
                                WorkflowWakeReason[Self.K].Manual, None, 0, 0
                            )
                        return DeadlineClear(True, output^)
                    except error:
                        raise WorkflowError.from_memory(error)
            raise WorkflowError(WorkflowError.MissingRun)

    def wake_deadline_now(
        self,
        run: Self.K,
        expected: RecordedDeadline[Self.K],
        now: UtcMillis,
        memory: PreparedMemory,
    ) raises WorkflowError -> DeadlineWake[Self.K, Self.B]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            for index in range(Self.runs):
                if case .some(ref record) = state[].run_table[index]:
                    if not record.handle.run.equals(run):
                        continue
                    var matches = (
                        record.status == WorkflowStatus.Suspended
                        and Bool(record.deadline)
                        and record.deadline.value().identity.equals(
                            expected.identity
                        )
                        and record.deadline.value().at.value()
                        == expected.at.value()
                        and Bool(record.waiting_on)
                        and record.waiting_on.value().kind
                        == WorkflowWait[Self.K].Deadline
                        and record.waiting_on.value().identity.equals(
                            expected.identity
                        )
                        and record.waiting_on.value().at
                        == Int(expected.at.value())
                        and expected.at.value() <= now.value()
                    )
                    try:
                        var output = snapshot_record(record, memory)
                        if not matches:
                            return DeadlineWake(False, output^)
                        var reason = WorkflowWakeReason[Self.K](
                            WorkflowWakeReason[Self.K].Deadline,
                            expected.identity.try_clone(),
                            0,
                            Int(expected.at.value()),
                        )
                        output.header.wake_reason = reason.try_clone()
                        output.header.status = WorkflowStatus.Ready
                        output.header.waiting_on = None
                        record.status = WorkflowStatus.Ready
                        record.waiting_on = None
                        record.wake_reason = reason^
                        return DeadlineWake(True, output^)
                    except error:
                        raise WorkflowError.from_memory(error)
            raise WorkflowError(WorkflowError.MissingRun)

    def wake_due_now(
        self, now: UtcMillis, memory: PreparedMemory
    ) raises WorkflowError -> PreparedValues[Self.K]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            if state[].closed:
                raise WorkflowError(WorkflowError.EngineShutdown)
            try:
                # Admit all output and mutation owners before the first wake.
                var output = PreparedValues[Self.K](memory, Self.runs)
                var reasons = PreparedValues[WorkflowWakeReason[Self.K]](
                    memory, Self.runs
                )
                var indices = PreparedValues[Int](memory, Self.runs)
                for index in range(Self.runs):
                    if case .some(ref record) = state[].run_table[index]:
                        if (
                            record.status != WorkflowStatus.Suspended
                            or not record.deadline
                            or not record.waiting_on
                        ):
                            continue
                        ref deadline = record.deadline.value()
                        ref waiting = record.waiting_on.value()
                        if (
                            waiting.kind != WorkflowWait[Self.K].Deadline
                            or not waiting.identity.equals(deadline.identity)
                            or waiting.at != Int(deadline.at.value())
                            or deadline.at.value() > now.value()
                        ):
                            continue
                        output.append(record.handle.run.try_clone())
                        reasons.append(
                            WorkflowWakeReason[Self.K](
                                WorkflowWakeReason[Self.K].Deadline,
                                deadline.identity.try_clone(),
                                0,
                                Int(deadline.at.value()),
                            )
                        )
                        indices.append(index)
                for offset in range(len(indices)):
                    ref record = (
                        state[].run_table[indices._unsafe_at(offset)].value()
                    )
                    record.status = WorkflowStatus.Ready
                    record.waiting_on = None
                    var reason = reasons.pop_front()
                    record.wake_reason = reason.take()
                return output^
            except error:
                raise WorkflowError.from_memory(error)

    def cancel_now(
        self, run: Self.K, force: Bool = False
    ) raises WorkflowError -> Int:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return _cancel(state[], run, force)

    def read_snapshot_now(
        self, run: Self.K, memory: PreparedMemory
    ) raises WorkflowError -> Optional[WorkflowSnapshot[Self.K, Self.B]]:
        from .history import read_snapshot_now

        return read_snapshot_now(self, run, memory)

    def inspect_race_now(
        self, run: Self.K, identity: Self.K
    ) raises WorkflowError -> Optional[RecordedRace[Self.K]]:
        from .journal.races import inspect_race_now

        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return inspect_race_now(state[], run, identity)

    def record_race_now(
        self, run: Self.K, race: RecordedRace[Self.K]
    ) raises WorkflowError -> RecordedRace[Self.K]:
        from .journal.races import record_race_now

        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return record_race_now(state[], run, race)

    def shutdown(
        self, policy: WorkflowShutdownPolicy
    ) -> WorkflowShutdownReport:
        from .journal.shutdown import shutdown

        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            return shutdown(state[], policy)

    def close(self):
        # SAFETY: this owner retains state while the gate serializes admission.
        var state = self._state._unsafe_mut_pointer()
        var lock = BlockingScopedLock(Pointer(to=state[].gate))
        with lock:
            state[].closed = True

    def snapshot_all(
        self,
        mut output: PreparedValues[WorkflowSnapshot[Self.K, Self.B]],
        memory: PreparedMemory,
    ) raises MemoryError:
        from .catalog import snapshot_all_fixed

        snapshot_all_fixed(self._state, output, memory)

    def definitions(
        self,
        mut output: PreparedValues[WorkflowRegistration[Self.K, Self.B]],
        memory: PreparedMemory,
    ) raises MemoryError:
        from .catalog import definitions_fixed

        definitions_fixed(self._state, output, memory)

    def snapshot_all(
        self,
        mut output: PreparedValues[TypedWorkflowSnapshot[Self.B]],
        memory: PreparedMemory,
    ) raises Variant[WorkflowError, MemoryError] where (
        Self.K == _ErasedIdentity
    ):
        from .typed_catalog import snapshot_all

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
        from .typed_catalog import definitions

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
