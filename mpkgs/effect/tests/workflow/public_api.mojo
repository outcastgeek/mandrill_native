"""External artifact consumer: owning public Workflow APIs and closed roles."""
from std.testing import assert_true, assert_equal
from std.utils import Variant
from effect import (
    HasMemory,
    PreparedMemory,
    PreparedValues,
    MemoryError,
    EffectConstruction,
    Durable,
    MemoryWorkflowEngine,
    PreparedWorkflowEngine,
    PreparedWorkflowCapacity,
    prepared_workflow_storage_bytes,
    HasWorkflowEngine,
    WorkflowError,
    WorkflowEngineError,
    PreparedWorkflowError,
    WorkflowRunId,
    WorkflowDefinitionId,
    WorkflowVersion,
    WorkflowRegistration,
    WorkflowHandle,
    WorkflowHead,
    WorkflowStatus,
    WorkflowCheckpoint,
    WorkflowSnapshot,
    WorkflowHistoryRecord,
    WorkflowStep,
    ResumableWorkflowDefinition,
    DurableRequiredQueue,
    DurableQueueWorkerError,
    WorkflowCommand,
    WorkflowInspect,
    WorkflowReply,
    WorkflowProxy,
    ClusterWorkflowEngine,
    immutable_bytes,
    EncodedWorkflowOutcome,
    WorkflowOutcomeKind,
    register,
    start,
    transition,
    inspect,
    restore_memory_workflow,
    TypedWorkflowReplayPolicy,
)
from effect.core.encoded import EncodedBytes
from effect.core.identity import IdentityTextError
from effect.core.outcome import Outcome
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    StableKey,
    PreparedKeyError,
)


@fieldwise_init
struct Value(Movable):
    var number: Int


@fieldwise_init
struct BusinessError(Movable):
    var code: Int


struct Domain(KeyDomain):
    comptime TAG = "workflow-public-artifact"


@fieldwise_init
struct Environment(HasMemory, HasWorkflowEngine):
    comptime Engine = MemoryWorkflowEngine[EncodedBytes]
    var frames: PreparedMemory
    var engine: Self.Engine

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def workflow_engine(ref self) -> ref[self] Self.Engine:
        return self.engine


def capacity(error: MemoryError) -> BusinessError:
    return BusinessError(error.code)


def public_case() raises Variant[
    Error,
    MemoryError,
    WorkflowError,
    IdentityTextError,
    PreparedKeyError,
    Variant[WorkflowError, MemoryError],
]:
    var memory = PreparedMemory(256, 65536)
    var limits = PreparedWorkflowCapacity(
        1, 1, 1, 1, 1, 1, 1, 1, 1, 128, 128, 1024
    )
    assert_true(prepared_workflow_storage_bytes[EncodedBytes](limits) > 0)
    var env = Environment(
        memory.try_clone(), MemoryWorkflowEngine[EncodedBytes].new(memory)
    )
    var construction = EffectConstruction[BusinessError, Environment](
        memory.try_clone(), capacity
    )
    var owning = Durable[Value, BusinessError, Environment].from_result_once(
        construction, Outcome[Value, BusinessError].success(Value(7))
    )
    var result = owning^._into_effect()._unsafe_run_exit(env)
    var value: Value
    try:
        value = result^.take()
    except reason:
        raise Error("public move-only durable result")
    assert_equal(value.number, 7)
    var namespace = KeyNamespace[Domain]("public".as_bytes(), memory)
    var run = WorkflowRunId.from_stable(
        StableKey[Domain].new(namespace, UInt64(1), memory)
    )
    var definition = WorkflowDefinitionId.from_bytes(
        immutable_bytes("public".as_bytes(), memory)
    )
    var version = WorkflowVersion(1)
    var bytes = immutable_bytes("value".as_bytes(), memory)
    var registration = register[Environment, WorkflowError.from_memory](
        WorkflowRegistration[EncodedBytes](
            definition.try_clone(), version, bytes.try_clone()
        ),
        memory,
    )
    var registered = registration._unsafe_run_exit(env)
    try:
        _ = registered^.take()
    except reason:
        raise Error("public registration")
    var description = start[Environment, WorkflowError.from_memory](
        WorkflowHandle(run.try_clone(), definition.try_clone(), version),
        bytes.try_clone(),
        memory,
    )
    var started = description._unsafe_run_exit(env)
    var actual: WorkflowHead[EncodedBytes]
    try:
        actual = started^.take()
    except reason:
        raise Error("public typed start")
    assert_true(actual.status.is_ready())
    var fence = actual.checkpoint()
    var next = transition[Environment, WorkflowError.from_memory](
        run.try_clone(), fence^, WorkflowStatus[EncodedBytes].running(), memory
    )
    _ = next^
    var definitions = PreparedValues[WorkflowRegistration[EncodedBytes]](
        memory, 1
    )
    env.engine.definitions(definitions, memory)
    var snapshots = PreparedValues[WorkflowSnapshot[EncodedBytes]](memory, 1)
    env.engine.snapshot_all(snapshots, memory)
    assert_equal(len(definitions), 1)
    assert_equal(len(snapshots), 1)
    var restored = restore_memory_workflow(
        definitions^,
        snapshots^,
        memory,
        TypedWorkflowReplayPolicy[EncodedBytes].strict(),
    )
    var replay_env = Environment(memory.try_clone(), restored^)
    var observation = inspect[Environment, WorkflowError.from_memory](
        run.try_clone(), memory
    )
    var observed = observation._unsafe_run_exit(replay_env)
    var replayed: Optional[WorkflowHead[EncodedBytes]]
    try:
        replayed = observed^.take()
    except reason:
        raise Error("public typed reconstruction")
    assert_true(replayed.value().handle.run.equals(run))
    assert_true(replayed.value().status.is_ready())
    var completed = WorkflowStatus[EncodedBytes].completed(
        EncodedWorkflowOutcome(WorkflowOutcomeKind.Succeeded, bytes.try_clone())
    )
    var checkpoint = WorkflowCheckpoint[EncodedBytes](completed^, UInt64(3))
    assert_true(checkpoint.status.outcome().value()[].payload.equals(bytes))
    var command = WorkflowCommand(WorkflowInspect(run.try_clone()))
    assert_true(
        command.with_run[Bool](
            lambda (selected: WorkflowRunId) {run} -> Bool: selected.equals(run)
        )
    )
    var step = WorkflowStep[Value, BusinessError].completed(
        Outcome[Value, BusinessError].success(Value(8))
    )
    assert_true(not step.is_suspended())
    var error = PreparedWorkflowError.engine(
        WorkflowEngineError.DefinitionConflict
    )
    assert_true(error.is_engine())


def main() raises:
    try:
        public_case()
    except error:
        raise Error("public Workflow artifact consumer failed")
