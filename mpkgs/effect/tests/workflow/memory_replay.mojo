"""Ordinary growing provider reconstruction and explicit migration source."""
from effect.workflow.types import WorkflowOutcomeKind
from std.utils import Variant
from std.sys import size_of, align_of
from std.testing import assert_true, assert_equal
from effect.workflow.memory_engine.runtime import MemoryWorkflowEngine
from effect.workflow.memory_engine.replay import (
    from_snapshots,
    from_registered_snapshots,
)
from effect.workflow.memory_engine.state import _State, _Run
from effect.workflow.journal.migration import (
    WorkflowMigration,
    WorkflowReplayPolicy,
)
from effect.workflow.history import WorkflowSnapshot
from effect.workflow.types import (
    WorkflowRegistration,
    WorkflowHandle,
    WorkflowError,
    WorkflowStatus,
    WorkflowCheckpoint,
    RecordedActivity,
    RecordedSignal,
    RecordedChild,
    RecordedRace,
    EncodedWorkflowOutcome,
)
from effect.workflow.codec import immutable_bytes
from effect.core.encoded import EncodedBytes
from effect.memory.storage import PreparedMemory, MemoryError
from effect.memory.buffer import PreparedValues

comptime Engine = MemoryWorkflowEngine[EncodedBytes, EncodedBytes]
comptime Snapshot = WorkflowSnapshot[EncodedBytes, EncodedBytes]
comptime Migration = WorkflowMigration[EncodedBytes, EncodedBytes]


@fieldwise_init
struct Transform(Movable, def(var Snapshot) raises WorkflowError -> Snapshot):
    var compatibility: EncodedBytes

    def __call__(self, var snapshot: Snapshot) raises WorkflowError -> Snapshot:
        try:
            snapshot.header.compatibility = self.compatibility.try_clone()
        except error:
            raise WorkflowError.from_memory(error)
        snapshot.header.handle.version = 2
        for index in range(len(snapshot.children)):
            snapshot.children.mutable_span()[index].handle.version = 2
        for index in range(len(snapshot.signals)):
            snapshot.signals.mutable_span()[index].version = 2
        return snapshot^


def restore_case() raises Variant[Error, MemoryError, WorkflowError]:
    var payloads = PreparedMemory(1024, 4096)
    var width = max(
        size_of[_State[EncodedBytes, EncodedBytes]](),
        32 * size_of[_Run[EncodedBytes, EncodedBytes]](),
    )
    var alignment = max(
        64,
        max(
            align_of[_State[EncodedBytes, EncodedBytes]](),
            align_of[_Run[EncodedBytes, EncodedBytes]](),
        ),
    )
    var metadata = PreparedMemory(256, width, alignment)
    var engine = Engine.new(metadata)
    var definition = immutable_bytes("definition".as_bytes(), payloads)
    var parent = immutable_bytes("parent".as_bytes(), payloads)
    var child = immutable_bytes("child".as_bytes(), payloads)
    var old = immutable_bytes("v1".as_bytes(), payloads)
    var updated = immutable_bytes("v2".as_bytes(), payloads)
    var input = immutable_bytes("input".as_bytes(), payloads)
    var activity = immutable_bytes("activity".as_bytes(), payloads)
    var signal = immutable_bytes("signal".as_bytes(), payloads)
    var compensation = immutable_bytes("compensation".as_bytes(), payloads)
    var race = immutable_bytes("race".as_bytes(), payloads)
    var registration = WorkflowRegistration(
        definition.try_clone(), 1, old.try_clone()
    )
    engine.register_now(registration)
    _ = engine.start_now(
        WorkflowHandle(parent.try_clone(), definition.try_clone(), 1), input
    )
    var child_handle = WorkflowHandle(
        child.try_clone(), definition.try_clone(), 1
    )
    _ = engine.start_now(child_handle, input)
    _ = engine.link_child_now(
        parent, RecordedChild(child_handle.try_clone(), input.try_clone())
    )
    _ = engine.record_activity_now(
        parent,
        RecordedActivity(
            activity.try_clone(),
            1,
            input.try_clone(),
            EncodedWorkflowOutcome(
                WorkflowOutcomeKind.Succeeded, input.try_clone()
            ),
        ),
    )
    _ = engine.deliver_signal_now(
        parent, RecordedSignal(signal.try_clone(), 1, input.try_clone())
    )
    _ = engine.register_compensation_now(parent, compensation, 1)
    _ = engine.finish_compensation_now(
        parent,
        compensation,
        EncodedWorkflowOutcome(
            WorkflowOutcomeKind.Succeeded, input.try_clone()
        ),
    )
    _ = engine.record_race_now(
        parent, RecordedRace(race.try_clone(), activity.try_clone(), 1)
    )
    var running = engine.transition_now(
        parent,
        WorkflowCheckpoint(WorkflowStatus.Ready, 0),
        WorkflowStatus.Running,
    )
    var parent_snapshot = engine.inspect_snapshot_now(parent, payloads)
    var child_snapshot = engine.inspect_snapshot_now(child, payloads)
    var snapshots: Array[Snapshot, 2] = [
        parent_snapshot.take(),
        child_snapshot.take(),
    ]
    var definitions: Array[
        WorkflowRegistration[EncodedBytes, EncodedBytes], 1
    ] = [WorkflowRegistration(definition.try_clone(), 1, old.try_clone())]
    var restored = from_registered_snapshots(
        Span(definitions).as_imm(), Span(snapshots).as_imm(), metadata
    )
    var strict_snapshot = restored.inspect_snapshot_now(parent, payloads)
    assert_true(Bool(strict_snapshot))
    assert_equal(strict_snapshot.value().header.status, WorkflowStatus.Ready)
    assert_equal(strict_snapshot.value().header.execution, running.execution)
    assert_equal(strict_snapshot.value().header.history_revision, UInt64(0))
    assert_equal(len(strict_snapshot.value().activities), 1)
    assert_equal(len(strict_snapshot.value().children), 1)
    assert_equal(len(strict_snapshot.value().signals), 1)
    assert_equal(len(strict_snapshot.value().compensations), 1)
    assert_equal(len(strict_snapshot.value().races), 1)
    assert_true(
        strict_snapshot.value().children.as_span()[0].handle.run.equals(child)
    )
    var target: Array[WorkflowRegistration[EncodedBytes, EncodedBytes], 1] = [
        WorkflowRegistration(definition.try_clone(), 2, updated.try_clone())
    ]
    var migrations = PreparedValues[Migration](payloads, 1)
    migrations.append(
        Migration.new(
            WorkflowRegistration(definition.try_clone(), 1, old.try_clone()),
            WorkflowRegistration(
                definition.try_clone(), 2, updated.try_clone()
            ),
            Transform(updated.try_clone()),
            payloads,
        )
    )
    var policy = WorkflowReplayPolicy[EncodedBytes, EncodedBytes].migrate(
        migrations^, payloads
    )
    var migrated = from_registered_snapshots(
        Span(target).as_imm(), Span(snapshots).as_imm(), metadata, policy
    )
    var actual = migrated.inspect_snapshot_now(parent, payloads)
    assert_equal(actual.value().header.handle.version, 2)
    assert_true(actual.value().header.compatibility.equals(updated))
    assert_equal(len(actual.value().activities), 1)
    assert_equal(len(actual.value().children), 1)
    assert_equal(actual.value().children.as_span()[0].handle.version, 2)
    assert_equal(actual.value().signals.as_span()[0].version, 2)
    assert_true(Bool(actual.value().compensations.as_span()[0].state.outcome()))
    assert_true(actual.value().races.as_span()[0].winner.equals(activity))
    var actual_child = migrated.inspect_now(child)
    assert_equal(actual_child.value().handle.version, 2)


def main() raises:
    try:
        restore_case()
    except error:
        raise Error("ordinary reconstruction")
