"""Actual caller clock coordinates recorded deadlines through cold Effects."""
from effect.workflow.types import WorkflowOutcomeKind
from effect.workflow.durable_clock import DurableClock, DurableClockError
from effect.workflow.typed import (
    PreparedWorkflowEngine,
    RecordedActivity as TypedActivity,
    WorkflowHandle as TypedHandle,
)
from effect.workflow.types import (
    HasWorkflowEngine,
    WorkflowError,
    WorkflowRegistration,
    WorkflowHandle,
    WorkflowStatus,
)
from effect.workflow.identity import (
    WorkflowRunId,
    WorkflowDefinitionId,
    WorkflowDeadlineId,
    WorkflowActivityId,
    WorkflowSignalId,
    WorkflowCompensationId,
    WorkflowRaceId,
    WorkflowVersion,
)
from effect.workflow.snapshot import WorkflowSnapshot, RecordedRace
from effect.workflow.signals import RecordedSignal
from effect.workflow.children import RecordedChild
from effect.workflow.types import EncodedWorkflowOutcome
from effect.workflow.wait import RecordedDeadline
from effect.core.identity import _ErasedIdentity
from effect.core.encoded import EncodedBytes
from effect.core.computation import Effect, HasMemory
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    KeySegment,
    OwnedKeySegments,
    StableKey,
)
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import PreparedMemory, Region, RegionKey, MemoryError
from effect.time.duration import HasWallClock, TestWallClock, UtcMillis
from std.sys import size_of
from std.testing import assert_equal, assert_true
from std.utils import Variant


struct Domain(KeyDomain):
    comptime TAG = "durable-clock"


struct Payloads:
    pass


comptime Engine = PreparedWorkflowEngine[EncodedBytes, 2, 2, 2]


@fieldwise_init
struct Environment(HasMemory, HasWallClock, HasWorkflowEngine):
    comptime Engine = PreparedWorkflowEngine[EncodedBytes, 2, 2, 2]
    comptime WallClockType = TestWallClock
    var frames: PreparedMemory
    var engine: Self.Engine
    var clock: TestWallClock

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def workflow_engine(ref self) -> ref[self] Self.Engine:
        return self.engine

    def wall_clock(ref self) -> ref[self] Self.WallClockType:
        return self.clock


def capacity(error: MemoryError) -> WorkflowError:
    return WorkflowError.from_memory(error)


def run[
    A: Movable & Deinitable, E: Movable & Deinitable
](var program: Effect[A, E, Environment], mut env: Environment) raises -> A:
    try:
        return program._unsafe_run_exit(env).take()
    except reason:
        raise Error("durable clock consumer failed")


def bytes(
    pool: PreparedBytePool, controls: PreparedMemory, value: UInt8
) raises MemoryError -> EncodedBytes:
    var buffer = pool.checkout()
    buffer.append(value)
    return EncodedBytes(buffer^.share(controls))


@fieldwise_init
struct DomainError(Movable):
    var code: Int


def main() raises:
    var memory = PreparedMemory(128, 32768)
    var namespace_bytes: Array[UInt8, 1] = [99]
    var namespace = KeyNamespace[Domain](Span(namespace_bytes).as_imm(), memory)
    var key = StableKey[Domain].new(
        namespace, OwnedKeySegments[1]([KeySegment.unsigned(1)]), memory
    )
    var run_id = WorkflowRunId.from_stable(key.try_clone())
    var deadline_id = WorkflowDeadlineId.from_stable(key^)
    var region = Region[Payloads](
        RegionKey[Payloads](), 4, size_of[ByteBuffer]()
    )
    var pool = PreparedBytePool(region^, memory, memory, 32)
    var name = bytes(pool, memory, UInt8(97))
    var definition: WorkflowDefinitionId
    try:
        definition = WorkflowDefinitionId.from_bytes(name^)
    except error:
        raise Error("definition identity")
    var raw_definition = _ErasedIdentity.from_text[
        WorkflowDefinitionId.RoleType, 2
    ](definition.try_clone())
    var raw_run = _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](
        run_id.try_clone()
    )
    var engine = Engine.prepare(memory, 128, 32, 512)
    var registration = WorkflowRegistration(
        raw_definition.try_clone(), 1, bytes(pool, memory, UInt8(1))
    )
    try:
        engine.register_now(registration)
    except error:
        raise Error("register")
    var input = bytes(pool, memory, UInt8(2))
    var handle = WorkflowHandle(
        raw_run.try_clone(), raw_definition.try_clone(), 1
    )
    try:
        _ = engine.start_now(handle, input)
    except error:
        raise Error("start")
    var activity_id = WorkflowActivityId.from_stable(
        StableKey[Domain].new(namespace, UInt64(2), memory)
    )
    var child_id = WorkflowRunId.from_stable(
        StableKey[Domain].new(namespace, UInt64(3), memory)
    )
    var signal_id = WorkflowSignalId.from_stable(
        StableKey[Domain].new(namespace, UInt64(4), memory)
    )
    var compensation_id = WorkflowCompensationId.from_stable(
        StableKey[Domain].new(namespace, UInt64(5), memory)
    )
    var race_id = WorkflowRaceId.from_stable(
        StableKey[Domain].new(namespace, UInt64(6), memory)
    )
    var version: WorkflowVersion
    try:
        version = WorkflowVersion(1)
    except error:
        raise Error("version")

    def prepare_histories() raises Variant[
        MemoryError, WorkflowError
    ] {
        engine,
        raw_run,
        activity_id,
        input,
        child_id,
        definition,
        version,
        signal_id,
        compensation_id,
        race_id,
    }:
        _ = engine.record_activity_now(
            raw_run,
            TypedActivity[EncodedBytes](
                activity_id.try_clone(),
                1,
                input.try_clone(),
                EncodedWorkflowOutcome(
                    WorkflowOutcomeKind.Succeeded, input.try_clone()
                ),
            )._erase(),
        )
        _ = engine.link_child_now(
            raw_run,
            RecordedChild[EncodedBytes](
                TypedHandle(
                    child_id.try_clone(), definition.try_clone(), version
                ),
                input.try_clone(),
            )._erase(),
        )
        _ = engine.deliver_signal_now(
            raw_run,
            RecordedSignal[EncodedBytes](
                signal_id.try_clone(), version, input.try_clone()
            )._erase(),
        )
        _ = engine.register_compensation_now(
            raw_run,
            _ErasedIdentity.from_stable[WorkflowCompensationId.RoleType, 6](
                compensation_id.try_clone()
            ),
            1,
        )
        _ = engine.record_race_now(
            raw_run,
            RecordedRace.new(
                race_id.try_clone(), activity_id.try_clone(), 1
            )._erase(),
        )

    try:
        prepare_histories()
    except error:
        raise Error("history preparation")
    var env = Environment(
        memory.try_clone(),
        engine.try_clone(),
        TestWallClock(memory, UtcMillis(0)),
    )
    var first = RecordedDeadline(deadline_id.try_clone(), UtcMillis(100))
    var second = RecordedDeadline(deadline_id.try_clone(), UtcMillis(200))
    var scheduled: WorkflowSnapshot[EncodedBytes] = run(
        DurableClock.schedule[Environment, capacity](
            run_id.try_clone(), first.try_clone(), memory
        ),
        env,
    )
    assert_true(scheduled.header.status.is_ready())
    assert_true(scheduled.header.handle.run.equals(run_id))
    assert_true(scheduled.activities._unsafe_at(0).identity.equals(activity_id))
    assert_true(scheduled.children._unsafe_at(0).handle.run.equals(child_id))
    assert_true(scheduled.signals._unsafe_at(0).identity.equals(signal_id))
    assert_true(
        scheduled.compensations._unsafe_at(0).identity.equals(compensation_id)
    )
    assert_true(scheduled.races._unsafe_at(0).identity.equals(race_id))
    assert_true(scheduled.races._unsafe_at(0).winner.equals(activity_id))
    var waiting = run(
        DurableClock.wait_until[Environment, capacity](
            run_id.try_clone(), first.try_clone(), memory
        ),
        env,
    )
    assert_true(waiting.is_waiting())
    _ = run(
        DurableClock.schedule[Environment, capacity](
            run_id.try_clone(), second.try_clone(), memory
        ),
        env,
    )
    env.clock.set(UtcMillis(250))
    var stale = run(
        DurableClock.wake_one[Environment, capacity](
            run_id.try_clone(), first.try_clone(), memory
        ),
        env,
    )
    assert_true(stale.is_unchanged())
    var uncleared = run(
        DurableClock.clear[Environment, capacity](
            run_id.try_clone(), first.try_clone(), memory
        ),
        env,
    )
    assert_true(uncleared.is_unchanged())
    var due = run(DurableClock.wake_due[Environment, capacity](memory), env)
    assert_equal(len(due), 1)
    assert_true(due._unsafe_at(0).equals(run_id))
    var cleared = run(
        DurableClock.clear[Environment, capacity](
            run_id.try_clone(), second.try_clone(), memory
        ),
        env,
    )
    assert_true(cleared.is_cleared())
    var cleared_snapshot = cleared^.into_snapshot()
    assert_equal(len(cleared_snapshot.activities), 1)
    assert_equal(len(cleared_snapshot.children), 1)
    assert_equal(len(cleared_snapshot.signals), 1)
    assert_equal(len(cleared_snapshot.compensations), 1)
    assert_equal(len(cleared_snapshot.races), 1)
    var third = RecordedDeadline(deadline_id.try_clone(), UtcMillis(300))
    _ = run(
        DurableClock.wait_until[Environment, capacity](
            run_id.try_clone(), third.try_clone(), memory
        ),
        env,
    )
    env.clock.set(UtcMillis(400))
    var woken = run(
        DurableClock.wake_one[Environment, capacity](
            run_id.try_clone(), third^, memory
        ),
        env,
    )
    assert_true(woken.is_woken())
    var woken_snapshot = woken^.into_snapshot()
    assert_true(woken_snapshot.header.handle.run.equals(run_id))
    assert_true(woken_snapshot.header.encoded_input.equals(input))
    assert_true(woken_snapshot.races._unsafe_at(0).winner.equals(activity_id))
    # Equal payload types remain distinct engine/clock arms and move custody.
    var cause = DurableClockError[DomainError, DomainError].engine(
        DomainError(7)
    )
    var engine_arm = False
    try:
        engine_arm = cause^.take_engine().code == 7
    except unexpected:
        _ = unexpected^
    assert_true(engine_arm)
    var clock_cause = DurableClockError[DomainError, DomainError].clock(
        DomainError(9)
    )
    var clock_arm = False
    try:
        clock_arm = clock_cause^.take_clock().code == 9
    except unexpected:
        _ = unexpected^
    assert_true(clock_arm)
