"""Workflow journal observations; runtime wrappers hold the engine gate."""
from .state import _State, _Run, check_identity
from ...core.encoded import EncodedValue
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues
from ...cache.index import CacheList
from .journal import row
from ..types import (
    WorkflowError,
    StoredWorkflowStatus as WorkflowStatus,
    EncodedWorkflowOutcome,
    StoredRecordedActivity,
    StoredRecordedSignal,
    StoredWorkflowWait as WorkflowWait,
    StoredWorkflowWakeReason as WorkflowWakeReason,
    StoredRecordedChild,
    StoredRecordedCompensation,
    StoredRecordedRace,
)
from ..history import StoredWorkflowSnapshot as WorkflowSnapshot


def find_run[
    K: EncodedValue, B: EncodedValue
](state: _State[K, B], run: K) -> Int:
    for index in range(len(state.runs)):
        if state.runs.get(index).handle.run.equals(run):
            return index
    return -1


def terminal(status: Int) -> Bool:
    return (
        status == WorkflowStatus.Completed
        or status == WorkflowStatus.Cancelled
        or status == WorkflowStatus.Abandoned
    )


def inspect_activity[
    K: EncodedValue, B: EncodedValue
](
    state: _State[K, B], run: K, identity: K, attempt: Int
) raises WorkflowError -> Optional[StoredRecordedActivity[K, B]]:
    var index = find_run(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = state.runs.get(index)
    for offset in range(len(record.activities)):
        ref prior = record.activities.get(offset)
        if prior.attempt == attempt and prior.identity.equals(identity):
            try:
                return Optional[StoredRecordedActivity[K, B]](
                    value=prior.try_clone()
                )
            except error:
                raise WorkflowError.from_memory(error)
    return None


def record_activity[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B], run: K, activity: StoredRecordedActivity[K, B]
) raises WorkflowError -> StoredRecordedActivity[K, B]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    if (
        activity.attempt <= 0
        or activity.attempt > Int(UInt32.max)
        or activity.identity.byte_length() == 0
    ):
        raise WorkflowError(WorkflowError.InvalidIdentity)
    if (
        activity.outcome.kind != EncodedWorkflowOutcome[B].Succeeded
        and activity.outcome.kind != EncodedWorkflowOutcome[B].Failed
    ):
        raise WorkflowError(WorkflowError.InvalidTransition)
    var index = find_run(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = row(state, index)
    var latest = 0
    for offset in range(len(record.activities)):
        ref prior = record.activities.get(offset)
        if not prior.identity.equals(activity.identity):
            continue
        latest = max(latest, prior.attempt)
        if prior.attempt == activity.attempt:
            if not prior.encoded_input.equals(
                activity.encoded_input
            ) or not prior.outcome.equals(activity.outcome):
                raise WorkflowError(WorkflowError.ActivityConflict)
            try:
                return prior.try_clone()
            except error:
                raise WorkflowError.from_memory(error)
    if latest > activity.attempt:
        raise WorkflowError(WorkflowError.ActivityAttemptConflict)
    if terminal(record.status):
        raise WorkflowError(WorkflowError.TerminalRun)
    try:
        var charge = record.prepare_history(
            state.capacity,
            identity1=activity.identity.byte_length(),
            payload1=activity.encoded_input.byte_length(),
            payload2=activity.outcome.payload.byte_length(),
        )
        var installed = activity.try_clone()
        var output = activity.try_clone()
        record.activities.try_reserve_additional(1)
        record.activities.push_reserved(installed^)
        record.publish_history(charge)
        # capacity=None in the reference leaves ordinary revision/byte
        # accounting unchanged; the real selected-R buffer still grows.
        return output^
    except error:
        raise WorkflowError.from_memory(error)


def inspect_signal[
    K: EncodedValue, B: EncodedValue
](
    state: _State[K, B], run: K, identity: K, version: Int
) raises WorkflowError -> Optional[StoredRecordedSignal[K, B]]:
    var index = find_run(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = state.runs.get(index)
    if record.handle.version != version:
        raise WorkflowError(WorkflowError.DefinitionMismatch)
    for offset in range(len(record.signals)):
        ref signal = record.signals.get(offset)
        if signal.identity.equals(identity):
            try:
                return Optional[StoredRecordedSignal[K, B]](
                    value=signal.try_clone()
                )
            except error:
                raise WorkflowError.from_memory(error)
    return None


def signal_matches[
    K: EncodedValue, B: EncodedValue
](record: _Run[K, B], identity: K, version: Int) -> Bool:
    if record.status != WorkflowStatus.Suspended or not record.waiting_on:
        return False
    ref waiting = record.waiting_on.value()
    return (
        waiting.kind == 0
        and waiting.version == version
        and waiting.identity.equals(identity)
    )


def deliver_signal[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B], run: K, signal: StoredRecordedSignal[K, B]
) raises WorkflowError -> StoredRecordedSignal[K, B]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    var index = find_run(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = row(state, index)
    if record.handle.version != signal.version:
        raise WorkflowError(WorkflowError.DefinitionMismatch)
    for offset in range(len(record.signals)):
        ref prior = record.signals.get(offset)
        if prior.identity.equals(signal.identity):
            if not prior.payload.equals(signal.payload):
                raise WorkflowError(WorkflowError.SignalConflict)
            try:
                return prior.try_clone()
            except error:
                raise WorkflowError.from_memory(error)
    if terminal(record.status):
        raise WorkflowError(WorkflowError.TerminalRun)
    var wake = signal_matches(record, signal.identity, signal.version)
    try:
        var charge = record.prepare_history(
            state.capacity,
            identity1=signal.identity.byte_length(),
            payload1=signal.payload.byte_length(),
        )
        var installed = signal.try_clone()
        var output = signal.try_clone()
        var reason: Optional[WorkflowWakeReason[K]] = None
        if wake:
            reason = WorkflowWakeReason[K](
                0, signal.identity.try_clone(), signal.version, 0
            )
        record.signals.try_reserve_additional(1)
        record.signals.push_reserved(installed^)
        record.publish_history(charge)
        if wake:
            record.status = WorkflowStatus.Ready
            record.waiting_on = None
            record.wake_reason = reason^
        return output^
    except error:
        raise WorkflowError.from_memory(error)


def wait_signal[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B], run: K, identity: K, version: Int
) raises WorkflowError -> Optional[StoredRecordedSignal[K, B]]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    var index = find_run(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = row(state, index)
    if record.handle.version != version:
        raise WorkflowError(WorkflowError.DefinitionMismatch)
    for offset in range(len(record.signals)):
        ref prior = record.signals.get(offset)
        if not prior.identity.equals(identity):
            continue
        var wake = signal_matches(record, identity, version)
        try:
            var output = prior.try_clone()
            var reason: Optional[WorkflowWakeReason[K]] = None
            if wake:
                reason = WorkflowWakeReason[K](
                    0, identity.try_clone(), version, 0
                )
            if wake:
                record.status = WorkflowStatus.Ready
                record.waiting_on = None
                record.wake_reason = reason^
            return Optional[StoredRecordedSignal[K, B]](value=output^)
        except error:
            raise WorkflowError.from_memory(error)
    if terminal(record.status):
        raise WorkflowError(WorkflowError.TerminalRun)
    try:
        check_identity(state.capacity, identity.byte_length())
        var waiting = WorkflowWait[K](0, identity.try_clone(), version, 0)
        record.status = WorkflowStatus.Suspended
        record.waiting_on = waiting^
        record.wake_reason = None
        return None
    except error:
        raise WorkflowError.from_memory(error)


trait _CloneRecord(Deinitable, Movable):
    def try_clone(self) raises MemoryError -> Self:
        ...


__extension StoredRecordedActivity(_CloneRecord):
    pass


__extension StoredRecordedSignal(_CloneRecord):
    pass


__extension StoredRecordedChild(_CloneRecord):
    pass


__extension StoredRecordedCompensation(_CloneRecord):
    pass


__extension StoredRecordedRace(_CloneRecord):
    pass


def _copy[
    T: _CloneRecord
](
    source: CacheList[T], memory: PreparedMemory
) raises MemoryError -> PreparedValues[T]:
    var output = PreparedValues[T](memory, len(source))
    for index in range(len(source)):
        output.append(source.get(index).try_clone())
    return output^


def memory_run_snapshot[
    K: EncodedValue, B: EncodedValue
](
    record: _Run[K, B], memory: PreparedMemory
) raises MemoryError -> WorkflowSnapshot[K, B]:
    var head = record.head()
    var activities = _copy(record.activities, memory)
    var children = _copy(record.children, memory)
    var signals = _copy(record.signals, memory)
    var compensations = _copy(record.compensations, memory)
    var races = _copy(record.races, memory)
    return WorkflowSnapshot[K, B](
        head^, activities^, children^, signals^, compensations^, races^
    )


def snapshot[
    K: EncodedValue, B: EncodedValue
](
    state: _State[K, B], run: K, memory: PreparedMemory
) raises WorkflowError -> Optional[WorkflowSnapshot[K, B]]:
    var index = find_run(state, run)
    if index < 0:
        return None
    try:
        return Optional[WorkflowSnapshot[K, B]](
            value=memory_run_snapshot(state.runs.get(index), memory)
        )
    except error:
        raise WorkflowError.from_memory(error)


from ..types import (
    StoredRecordedDeadline as RecordedDeadline,
    DeadlineWait,
    StoredDeadlineClear as DeadlineClear,
    StoredDeadlineWake as DeadlineWake,
)
from ...time.duration import UtcMillis


def _deadline_matches[
    K: EncodedValue, B: EncodedValue
](record: _Run[K, B], expected: RecordedDeadline[K]) -> Bool:
    return (
        Bool(record.deadline)
        and record.deadline.value().identity.equals(expected.identity)
        and record.deadline.value().at.value() == expected.at.value()
    )


def _waiting_deadline[
    K: EncodedValue, B: EncodedValue
](record: _Run[K, B], expected: RecordedDeadline[K]) -> Bool:
    return (
        Bool(record.waiting_on)
        and record.waiting_on.value().kind == WorkflowWait[K].Deadline
        and record.waiting_on.value().identity.equals(expected.identity)
        and record.waiting_on.value().at == Int(expected.at.value())
    )


def wait_deadline[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B],
    run: K,
    deadline: RecordedDeadline[K],
    now: UtcMillis,
) raises WorkflowError -> DeadlineWait:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    var index = find_run(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = row(state, index)
    if terminal(record.status):
        raise WorkflowError(WorkflowError.TerminalRun)
    var due = deadline.at.value() <= now.value()
    try:
        check_identity(state.capacity, deadline.identity.byte_length())
        var retained = deadline.try_clone()
        var waiting: Optional[WorkflowWait[K]] = None
        var reason: Optional[WorkflowWakeReason[K]] = None
        if due:
            reason = WorkflowWakeReason[K](
                WorkflowWakeReason[K].Deadline,
                deadline.identity.try_clone(),
                0,
                Int(deadline.at.value()),
            )
        else:
            waiting = WorkflowWait[K](
                WorkflowWait[K].Deadline,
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


def set_deadline[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B],
    run: K,
    deadline: RecordedDeadline[K],
    memory: PreparedMemory,
) raises WorkflowError -> WorkflowSnapshot[K, B]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    var index = find_run(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = row(state, index)
    if terminal(record.status):
        raise WorkflowError(WorkflowError.TerminalRun)
    try:
        check_identity(state.capacity, deadline.identity.byte_length())
        var retained = deadline.try_clone()
        var output = memory_run_snapshot(record, memory)
        output.header.deadline = deadline.try_clone()
        var replace_wait = (
            record.status == WorkflowStatus.Suspended
            and Bool(record.waiting_on)
            and record.waiting_on.value().kind == WorkflowWait[K].Deadline
        )
        var waiting: Optional[WorkflowWait[K]] = None
        if replace_wait:
            waiting = WorkflowWait[K](
                WorkflowWait[K].Deadline,
                deadline.identity.try_clone(),
                0,
                Int(deadline.at.value()),
            )
            output.header.waiting_on = waiting.value().try_clone()
        record.deadline = retained^
        if replace_wait:
            record.waiting_on = waiting^
        return output^
    except error:
        raise WorkflowError.from_memory(error)


def clear_deadline[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B],
    run: K,
    expected: RecordedDeadline[K],
    memory: PreparedMemory,
) raises WorkflowError -> DeadlineClear[K, B]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    var index = find_run(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = row(state, index)
    if terminal(record.status):
        raise WorkflowError(WorkflowError.TerminalRun)
    var matches = _deadline_matches(record, expected)
    try:
        var output = memory_run_snapshot(record, memory)
        if not matches:
            return DeadlineClear(False, output^)
        var waiting = _waiting_deadline(record, expected)
        output.header.deadline = None
        if waiting:
            output.header.waiting_on = None
            output.header.status = WorkflowStatus.Ready
            output.header.wake_reason = WorkflowWakeReason[K](
                WorkflowWakeReason[K].Manual, None, 0, 0
            )
        record.deadline = None
        if waiting:
            record.waiting_on = None
            record.status = WorkflowStatus.Ready
            record.wake_reason = WorkflowWakeReason[K](
                WorkflowWakeReason[K].Manual, None, 0, 0
            )
        return DeadlineClear(True, output^)
    except error:
        raise WorkflowError.from_memory(error)


def wake_deadline[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B],
    run: K,
    expected: RecordedDeadline[K],
    now: UtcMillis,
    memory: PreparedMemory,
) raises WorkflowError -> DeadlineWake[K, B]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    var index = find_run(state, run)
    if index < 0:
        raise WorkflowError(WorkflowError.MissingRun)
    ref record = row(state, index)
    var matches = (
        record.status == WorkflowStatus.Suspended
        and _deadline_matches(record, expected)
        and _waiting_deadline(record, expected)
        and expected.at.value() <= now.value()
    )
    try:
        var output = memory_run_snapshot(record, memory)
        if not matches:
            return DeadlineWake(False, output^)
        var reason = WorkflowWakeReason[K](
            WorkflowWakeReason[K].Deadline,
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


def wake_due[
    K: EncodedValue, B: EncodedValue
](
    mut state: _State[K, B], now: UtcMillis, memory: PreparedMemory
) raises WorkflowError -> PreparedValues[K]:
    if state.closed:
        raise WorkflowError(WorkflowError.EngineShutdown)
    try:
        # Reserve every returned identity and installed wake owner before
        # changing the first run. These are physical R buffers, not run limits.
        var output = PreparedValues[K](memory, len(state.runs))
        var reasons = PreparedValues[WorkflowWakeReason[K]](
            memory, len(state.runs)
        )
        var indices = PreparedValues[Int](memory, len(state.runs))
        for index in range(len(state.runs)):
            ref record = state.runs.get(index)
            if record.status != WorkflowStatus.Suspended or not record.deadline:
                continue
            ref deadline = record.deadline.value()
            if (
                not _waiting_deadline(record, deadline)
                or deadline.at.value() > now.value()
            ):
                continue
            output.append(record.handle.run.try_clone())
            reasons.append(
                WorkflowWakeReason[K](
                    WorkflowWakeReason[K].Deadline,
                    deadline.identity.try_clone(),
                    0,
                    Int(deadline.at.value()),
                )
            )
            indices.append(index)
        for offset in range(len(indices)):
            ref record = row(state, indices._unsafe_at(offset))
            record.status = WorkflowStatus.Ready
            record.waiting_on = None
            var reason = reasons.pop_front()
            record.wake_reason = reason.take()
        return output^
    except error:
        raise WorkflowError.from_memory(error)
