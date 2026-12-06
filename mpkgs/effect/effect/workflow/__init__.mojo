"""Role-checked public Workflow operations and explicitly owned encoded data."""
from .types import (
    WorkflowError,
    EncodedWorkflowOutcome,
    WorkflowOutcomeKind,
    WorkflowBytes,
    WorkflowEngine,
    HasWorkflowEngine,
    DurableWorkflowEngine,
)
from .identity import (
    WorkflowRunId,
    WorkflowDefinitionId,
    WorkflowActivityId,
    WorkflowSignalId,
    WorkflowDeadlineId,
    WorkflowCompensationId,
    WorkflowRaceId,
)
from .typed import (
    PreparedWorkflowEngine,
    WorkflowVersion,
    WorkflowHandle,
    WorkflowRegistration,
    WorkflowHead,
    RecordedActivity,
    register,
    start,
    inspect,
    transition,
    inspect_activity,
    record_activity,
    complete,
    activity,
)

from .wait import (
    WorkflowWait,
    WorkflowWakeReason,
    SignalCondition,
    RecordedDeadline,
)
from .signals import (
    RecordedSignal,
    SignalWait,
    deliver_signal,
    inspect_signal,
    wait_signal,
)

from .deadlines import wait_deadline
from .types import DeadlineWait

from .codec import (
    WorkflowCodecError,
    immutable_bytes,
    encode_json,
    decode_json,
    encode_outcome,
    decode_outcome,
)
from .definition import WorkflowDefinition
from .activity_definition import WorkflowActivity
from .durable import Durable, DurableContext
from .durable_deferred import (
    DurableDeferred,
    DurableSignalError,
    DurableSignalWait,
)
from .typed_activity import (
    ActivityRunError,
    ActivityAttempt,
    TypedWorkflowActivity,
    run_activity,
)
from .durable_native import (
    NativeDurableBodyFactory,
    NativeDurableOnceBodyFactory,
)
from .compensation import (
    WorkflowCompensation,
    CompensationRunError,
    CompensatedFailure,
)
from .history import (
    PreparedWorkflowHistoryCursor,
    PreparedWorkflowHistoryStorage,
    PreparedWorkflowHistoryPage,
    PreparedWorkflowHistoryError,
    read_history_page,
    read_snapshot_now,
)
from .children import RecordedChild, ChildWait, DurableChild
from .deadlines import DeadlineClear, DeadlineWake
from .durable_clock import DurableClock, DurableClockError
from .durable_branch import DurableBranch
from .durable_retry import DurableRetry, DurableRetryError, DurableRetryPolicy
from .execution import (
    TypedWorkflowDefinition,
    WorkflowRunError,
    WorkflowRunResult,
)
from .journal.replay import WorkflowReplayPolicy, from_snapshots
from .journal.migration import WorkflowMigration
from .journal.shutdown import WorkflowShutdownPolicy, WorkflowShutdownReport
from .snapshot import (
    WorkflowSnapshot,
    WorkflowHistoryRecord,
    RecordedCompensation,
    RecordedRace,
)
from .types import CompensationState
from .lifecycle_types import WorkflowStatus, WorkflowCheckpoint
from .durable_parallel import DurableParallel, DurableParallelError
from .durable_queue import DurableQueue, DurableQueueError
from .errors import WorkflowEngineError, PreparedWorkflowError, prepared_exit
from .memory_engine import MemoryWorkflowEngine as _MemoryWorkflowEngine
from ..core.encoded import EncodedValue as _EncodedValue
from ..core.identity import _ErasedIdentity
from ..memory.storage import MemoryError as _MemoryError

comptime MemoryWorkflowEngine[B: _EncodedValue] = _MemoryWorkflowEngine[
    _ErasedIdentity, B
]
from .memory_engine.capacity import PreparedWorkflowCapacity


def prepared_workflow_storage_bytes[
    B: _EncodedValue
](capacity: PreparedWorkflowCapacity) raises _MemoryError -> Int:
    return capacity.storage_bytes[_ErasedIdentity, B]()


from .memory_engine import replay as _memory_replay
from .memory_engine.typed_replay import (
    restore_memory_workflow,
    TypedWorkflowMigration,
    TypedWorkflowReplayPolicy,
)
from .memory_engine import pages as _memory_pages
from . import catalog as _catalog
from .memory_engine.pages import (
    MemoryWorkflowHistoryCursor,
    MemoryWorkflowHistoryPage,
    MemoryWorkflowHistoryRecords,
    read_memory_history_page,
)
from .execution import WorkflowStep, ResumableWorkflowDefinition
from .children import (
    DurableChildError,
    ChildTerminal,
    link_child,
    wait_child,
    start_child,
    cancel_children,
)
from .types import CancellationOutcome
from .durable_clock import DurableClockEffect
from .durable_race import DurableRace, DurableRaceError
from .durable_queue import (
    DurableQueueEffect,
    DurableQueueWorkerEffect,
    DurableQueueWorkerError,
    DurableRequiredQueue,
)
from . import durable_dsl
from .durable_dsl import activity as durable_activity
from . import proxy as workflow_proxy
from .proxy import (
    HasWorkflowReplyStorage,
    WorkflowCommand,
    WorkflowReply,
    WorkflowSnapshotReply,
    WorkflowProxy,
    WorkflowProxyError,
    ClusterWorkflowEngine,
    ClusterWorkflowError,
    WorkflowStart,
    WorkflowActivity as WorkflowActivityCommand,
    WorkflowChild,
    WorkflowWaitChild,
    WorkflowInspectActivity,
    WorkflowSignal,
    WorkflowInspectSignal,
    WorkflowWaitSignal,
    WorkflowResume,
    WorkflowTransition,
    WorkflowCancel,
    WorkflowForceInterrupt,
    WorkflowDeadline,
    WorkflowClearDeadline,
    WorkflowWaitDeadline,
    WorkflowWakeDue,
    WorkflowRegisterCompensation,
    WorkflowFinishCompensation,
    WorkflowPendingCompensations,
    WorkflowInspectRace,
    WorkflowRecordRace,
    WorkflowInspect,
    WorkflowComplete,
)

from .types import (
    StoredWorkflowStatus,
    StoredWorkflowCheckpoint,
    StoredWorkflowHandle,
    StoredWorkflowRegistration,
    StoredWorkflowHead,
    StoredRecordedActivity,
    StoredRecordedDeadline,
    StoredWorkflowWait,
    StoredWorkflowWakeReason,
    StoredRecordedSignal,
    StoredRecordedChild,
    StoredRecordedCompensation,
    StoredRecordedRace,
    StoredDeadlineWake,
    StoredDeadlineClear,
)
from .history import (
    StoredWorkflowHistoryRecord,
    StoredWorkflowSnapshot,
    FixedWorkflowHistoryCursor,
    FixedWorkflowHistoryPage,
)
