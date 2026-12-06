"""Cold workflow control operations; the concrete journal is supplied by R."""
from ..core.computation import Effect
from ..core.outcome import Outcome
from ..memory.storage import HasMemory, PreparedMemory, MemoryError
from .types import (
    HasWorkflowEngine,
    StoredWorkflowRegistration as WorkflowRegistration,
    StoredWorkflowHandle as WorkflowHandle,
    StoredWorkflowHead as WorkflowHead,
    StoredWorkflowCheckpoint as WorkflowCheckpoint,
    StoredRecordedActivity as RecordedActivity,
    EncodedWorkflowOutcome,
)


def _register[
    R: HasMemory & HasWorkflowEngine
](
    capture: WorkflowRegistration[R.Engine.Key, R.Engine.Bytes], mut env: R
) -> Outcome[NoneType, R.Engine.Error]:
    try:
        env.workflow_engine().register_now(capture)
        return Outcome[NoneType, R.Engine.Error].success(None)
    except error:
        return Outcome[NoneType, R.Engine.Error].failure(error^)


def register[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var registration: WorkflowRegistration[R.Engine.Key, R.Engine.Bytes],
    mut construction: PreparedMemory,
) -> Effect[NoneType, R.Engine.Error, R]:
    return Effect[NoneType, R.Engine.Error, R].leaf[
        WorkflowRegistration[R.Engine.Key, R.Engine.Bytes],
        _register[R],
        on_memory,
    ](registration^, construction)


def _start[
    R: HasMemory & HasWorkflowEngine
](
    capture: Tuple[WorkflowHandle[R.Engine.Key], R.Engine.Bytes], mut env: R
) -> Outcome[WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error]:
    try:
        return Outcome[
            WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error
        ].success(env.workflow_engine().start_now(capture[0], capture[1]))
    except error:
        return Outcome[
            WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error
        ].failure(error^)


def start[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var handle: WorkflowHandle[R.Engine.Key],
    var input: R.Engine.Bytes,
    mut construction: PreparedMemory,
) -> Effect[WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error, R]:
    return Effect[
        WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error, R
    ].leaf[
        Tuple[WorkflowHandle[R.Engine.Key], R.Engine.Bytes],
        _start[R],
        on_memory,
    ](
        (handle^, input^), construction
    )


def _inspect[
    R: HasMemory & HasWorkflowEngine
](run: R.Engine.Key, mut env: R) -> Outcome[
    Optional[WorkflowHead[R.Engine.Key, R.Engine.Bytes]], R.Engine.Error
]:
    try:
        return Outcome[
            Optional[WorkflowHead[R.Engine.Key, R.Engine.Bytes]], R.Engine.Error
        ].success(env.workflow_engine().inspect_now(run))
    except error:
        return Outcome[
            Optional[WorkflowHead[R.Engine.Key, R.Engine.Bytes]], R.Engine.Error
        ].failure(error^)


def inspect[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](var run: R.Engine.Key, mut construction: PreparedMemory) -> Effect[
    Optional[WorkflowHead[R.Engine.Key, R.Engine.Bytes]], R.Engine.Error, R
]:
    return Effect[
        Optional[WorkflowHead[R.Engine.Key, R.Engine.Bytes]], R.Engine.Error, R
    ].leaf[R.Engine.Key, _inspect[R], on_memory](run^, construction)


def _transition[
    R: HasMemory & HasWorkflowEngine
](capture: Tuple[R.Engine.Key, WorkflowCheckpoint, Int], mut env: R) -> Outcome[
    WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error
]:
    try:
        return Outcome[
            WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error
        ].success(
            env.workflow_engine().transition_now(
                capture[0], capture[1], capture[2]
            )
        )
    except error:
        return Outcome[
            WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error
        ].failure(error^)


def transition[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: R.Engine.Key,
    expected: WorkflowCheckpoint,
    next_status: Int,
    mut construction: PreparedMemory,
) -> Effect[WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error, R]:
    return Effect[
        WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error, R
    ].leaf[
        Tuple[R.Engine.Key, WorkflowCheckpoint, Int], _transition[R], on_memory
    ](
        (run^, expected, next_status), construction
    )


def _record_activity[
    R: HasMemory & HasWorkflowEngine
](
    capture: Tuple[
        R.Engine.Key, RecordedActivity[R.Engine.Key, R.Engine.Bytes]
    ],
    mut env: R,
) -> Outcome[RecordedActivity[R.Engine.Key, R.Engine.Bytes], R.Engine.Error]:
    try:
        return Outcome[
            RecordedActivity[R.Engine.Key, R.Engine.Bytes], R.Engine.Error
        ].success(
            env.workflow_engine().record_activity_now(capture[0], capture[1])
        )
    except error:
        return Outcome[
            RecordedActivity[R.Engine.Key, R.Engine.Bytes], R.Engine.Error
        ].failure(error^)


def record_activity[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: R.Engine.Key,
    var activity: RecordedActivity[R.Engine.Key, R.Engine.Bytes],
    mut construction: PreparedMemory,
) -> Effect[RecordedActivity[R.Engine.Key, R.Engine.Bytes], R.Engine.Error, R]:
    return Effect[
        RecordedActivity[R.Engine.Key, R.Engine.Bytes], R.Engine.Error, R
    ].leaf[
        Tuple[R.Engine.Key, RecordedActivity[R.Engine.Key, R.Engine.Bytes]],
        _record_activity[R],
        on_memory,
    ](
        (run^, activity^), construction
    )


def _inspect_activity[
    R: HasMemory & HasWorkflowEngine
](capture: Tuple[R.Engine.Key, R.Engine.Key, Int], mut env: R) -> Outcome[
    Optional[RecordedActivity[R.Engine.Key, R.Engine.Bytes]], R.Engine.Error
]:
    try:
        return Outcome[
            Optional[RecordedActivity[R.Engine.Key, R.Engine.Bytes]],
            R.Engine.Error,
        ].success(
            env.workflow_engine().inspect_activity_now(
                capture[0], capture[1], capture[2]
            )
        )
    except error:
        return Outcome[
            Optional[RecordedActivity[R.Engine.Key, R.Engine.Bytes]],
            R.Engine.Error,
        ].failure(error^)


def inspect_activity[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: R.Engine.Key,
    var identity: R.Engine.Key,
    attempt: Int,
    mut construction: PreparedMemory,
) -> Effect[
    Optional[RecordedActivity[R.Engine.Key, R.Engine.Bytes]], R.Engine.Error, R
]:
    return Effect[
        Optional[RecordedActivity[R.Engine.Key, R.Engine.Bytes]],
        R.Engine.Error,
        R,
    ].leaf[
        Tuple[R.Engine.Key, R.Engine.Key, Int], _inspect_activity[R], on_memory
    ](
        (run^, identity^, attempt), construction
    )


def _complete[
    R: HasMemory & HasWorkflowEngine
](
    capture: Tuple[R.Engine.Key, EncodedWorkflowOutcome[R.Engine.Bytes]],
    mut env: R,
) -> Outcome[WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error]:
    try:
        return Outcome[
            WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error
        ].success(env.workflow_engine().complete_now(capture[0], capture[1]))
    except error:
        return Outcome[
            WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error
        ].failure(error^)


def complete[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: R.Engine.Key,
    var outcome: EncodedWorkflowOutcome[R.Engine.Bytes],
    mut construction: PreparedMemory,
) -> Effect[WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error, R]:
    return Effect[
        WorkflowHead[R.Engine.Key, R.Engine.Bytes], R.Engine.Error, R
    ].leaf[
        Tuple[R.Engine.Key, EncodedWorkflowOutcome[R.Engine.Bytes]],
        _complete[R],
        on_memory,
    ](
        (run^, outcome^), construction
    )
