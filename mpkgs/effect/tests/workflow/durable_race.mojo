"""Concrete recorded-winner journal and replay source; compile only during source phase."""
from typed import Env, Engine, App, Payloads
from effect.workflow.identity import (
    WorkflowRunId,
    WorkflowRaceId,
    WorkflowActivityId,
    WorkflowDefinitionId,
    WorkflowDeadlineId,
    WorkflowSignalId,
    WorkflowVersion,
)
from effect.workflow.types import (
    WorkflowError,
    RecordedActivity,
    RecordedRace,
    WorkflowRegistration,
    WorkflowHandle,
)
from effect.workflow.activity_definition import WorkflowActivity
from effect.workflow.durable_branch import DurableBranch
from effect.workflow.durable_race import DurableRaceError, _replay_recorded
from effect.workflow.typed_activity import ActivityRunError, ActivityAttempt
from effect.workflow.codec import immutable_bytes
from effect.core.identity import _ErasedIdentity
from effect.core.computation import Effect, EffectConstruction
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.core.encoded import EncodedBytes
from effect.schema import JsonValue, ParseLimits
from effect.schema.scalar import json_i64, json_bool
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.data.primary_key import StableKey
from effect.memory.storage import PreparedMemory, MemoryError, Region, RegionKey
from effect.encoding.bytes import ByteBuffer, PreparedBytePool
from std.sys import size_of
from std.testing import assert_equal

comptime ErrorType = DurableRaceError[WorkflowError, Int]


def capacity(error: MemoryError) -> ErrorType:
    return .engine(WorkflowError.from_memory(error))


@fieldwise_init
struct Body(Movable, def() -> Effect[Outcome[Int64, Bool], Int, Env]):
    def __call__(self) -> Effect[Outcome[Int64, Bool], Int, Env]:
        return .refused(MemoryError(MemoryError.NoSlot), body_capacity)


def body_capacity(error: MemoryError) -> Int:
    return error.code


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = ErrorType

    def refusal(self, var reason: Refusal) -> ErrorType:
        return .engine(WorkflowError(WorkflowError.Storage, reason.code))

    def interruption(self) -> ErrorType:
        return .engine(WorkflowError(100))

    def provider_failure(self, reason: ProviderFailure) -> ErrorType:
        return .engine(WorkflowError(101, reason.code))

    def defect(self, var reason: Defect) -> ErrorType:
        return .engine(WorkflowError(102))

    def finalization(self, var reason: Finalization[ErrorType]) -> ErrorType:
        return .engine(WorkflowError(103))


def recorded_replay() raises:
    var key_memory = PreparedMemory(16, 256)
    var encoded: Array[UInt8, 69] = [
        1,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        3,
        97,
        112,
        112,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        2,
        110,
        115,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        3,
        1,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        2,
        104,
        105,
        2,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        2,
        0,
        255,
        3,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        8,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        42,
    ]
    var key = StableKey[App].from_encoded(Span(encoded).as_imm(), key_memory)
    var deadline_id = WorkflowDeadlineId.from_stable(key.try_clone())
    var signal_id = WorkflowSignalId.from_stable(key.try_clone())
    var activity_id = WorkflowActivityId.from_stable(key.try_clone())
    var run = WorkflowRunId.from_stable(key^)
    var backing = PreparedMemory(4, 64)
    var controls = PreparedMemory(5, 512)
    var slots = Region[Payloads](
        RegionKey[Payloads](), 4, size_of[ByteBuffer]()
    )
    var pool = PreparedBytePool(slots^, backing, controls, 32)
    var name_bytes = pool.checkout()
    name_bytes.append(UInt8(97))
    var name = EncodedBytes(name_bytes^.share(controls))
    var definition: WorkflowDefinitionId
    try:
        definition = WorkflowDefinitionId.from_bytes(name^)
    except error:
        raise Error("definition name", error.code)
    var signature_bytes = pool.checkout()
    signature_bytes.append(UInt8(1))
    var signature = EncodedBytes(signature_bytes^.share(controls))
    var input_bytes = pool.checkout()
    input_bytes.append(UInt8(2))
    var input = EncodedBytes(input_bytes^.share(controls))
    var version: WorkflowVersion
    try:
        version = WorkflowVersion(UInt32(1))
    except error:
        raise Error("version", error.code)
    var state = PreparedMemory(1, 65536)
    var engine = Engine.prepare(state, 128, 1024, 4096)
    var env = Env(PreparedMemory(16, 4096), engine.try_clone(), 0)
    var construction = PreparedMemory(32, 4096)
    var codecs = PreparedMemory(256, 4096)
    var race_id = WorkflowRaceId.from_stable(
        StableKey[App].from_encoded(Span(encoded).as_imm(), key_memory)
    )
    var left_id = WorkflowActivityId.from_stable(
        StableKey[App].from_encoded(Span(encoded).as_imm(), key_memory)
    )
    encoded[68] = 43
    var right_id = WorkflowActivityId.from_stable(
        StableKey[App].from_encoded(Span(encoded).as_imm(), key_memory)
    )
    var raw_run = _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](
        run.try_clone()
    )
    var raw_definition = _ErasedIdentity.from_text[
        WorkflowDefinitionId.RoleType, 2
    ](definition^)
    var registration = WorkflowRegistration(
        raw_definition.try_clone(), 1, signature^
    )
    var handle = WorkflowHandle(raw_run.try_clone(), raw_definition^, 1)
    try:
        engine.register_now(registration)
        _ = engine.start_now(handle, input)
    except error:
        raise Error("run setup", error.code)
    var limits = ParseLimits(1024, 32, 128, 32, 8)
    var left = WorkflowActivity[Int64, Bool].from_codecs(
        left_id.try_clone(), json_i64(codecs), json_bool(codecs), limits, codecs
    )
    var right = WorkflowActivity[Int64, Bool].from_codecs(
        right_id.try_clone(),
        json_i64(codecs),
        json_bool(codecs),
        limits,
        codecs,
    )
    var outcome: type_of(left.encode(Outcome[Int64, Bool].success(123)))
    try:
        outcome = left.encode(Outcome[Int64, Bool].success(123))
    except error:
        raise Error("encoded activity")
    var empty = Array[UInt8, 0]()
    var raw_winner = _ErasedIdentity.from_stable[
        WorkflowActivityId.RoleType, 3
    ](left_id^)
    var raw_race = _ErasedIdentity.from_stable[WorkflowRaceId.RoleType, 7](
        race_id.try_clone()
    )
    var activity = RecordedActivity(
        raw_winner.try_clone(),
        1,
        immutable_bytes(Span(empty).as_imm(), codecs),
        outcome^,
    )
    var chosen = RecordedRace(raw_race.try_clone(), raw_winner.try_clone(), 1)
    var stored: RecordedRace[Engine.Key]
    var repeated: RecordedRace[Engine.Key]
    var inspected: Optional[RecordedRace[Engine.Key]]
    try:
        _ = engine.record_activity_now(raw_run, activity)
        stored = engine.record_race_now(raw_run, chosen)
        repeated = engine.record_race_now(raw_run, chosen)
        inspected = engine.inspect_race_now(raw_run, raw_race)
    except error:
        raise Error("race journal", error.code)
    assert_equal(stored.attempt, repeated.attempt)
    assert stored.winner.equals(repeated.winner)
    assert Bool(inspected)
    var target = EffectConstruction[ErrorType, Env](
        construction.try_clone(), capacity
    )
    var source = EffectConstruction[ActivityRunError[WorkflowError, Int], Env](
        construction.try_clone(), ActivityRunError[WorkflowError, Int].memory
    )
    var program = _replay_recorded[Int64, Bool, Int, Env, Body, Body, capacity](
        run^,
        race_id^,
        ActivityAttempt(UInt32(1)),
        DurableBranch[Int64, Bool, Int, Env, Body].new(left^, Body(), codecs),
        DurableBranch[Int64, Bool, Int, Env, Body].new(right^, Body(), codecs),
        source,
        target,
    )
    var result = program.run[Policy](env, Policy())
    assert result.is_success()
    var selected: Optional[Outcome[Int64, Bool]]
    try:
        selected = result^.take()
    except failure:
        raise Error("replay", failure.kind())
    assert Bool(selected)
    var decoded: Int64
    try:
        decoded = selected.take().take()
    except domain:
        raise Error("unexpected domain", domain)
    assert_equal(decoded, Int64(123))


from std.utils import Variant
from std.collections import Array
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from std.sys import size_of, align_of
from max.gpu.host import DeviceContext
from typed import Policy as WorkflowPolicy
from effect.workflow.typed import PreparedWorkflowEngine
from effect.workflow.durable_retry import DurableRetryError, DurableRetryPolicy
from effect.workflow.durable_race import DurableRace, DurableRaceError
from effect.workflow.durable_branch import DurableBranch
from effect.workflow.activity_definition import WorkflowActivity
from effect.workflow.typed_activity import ActivityAttempt
from effect.workflow.typed import (
    register,
    start,
    WorkflowRegistration as TypedWorkflowRegistration,
    WorkflowHandle as TypedWorkflowHandle,
)
from effect.workflow.codec import immutable_bytes
from effect.workflow.identity import (
    WorkflowRunId,
    WorkflowActivityId,
    WorkflowDefinitionId,
    WorkflowVersion,
)
from effect.workflow.engine import _State
from effect.workflow.types import HasWorkflowEngine, WorkflowError
from effect.core.identity import _ErasedIdentity
from effect.core.encoded import EncodedBytes
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.core.outcome import (
    Outcome,
    FailureReason,
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    SharedSlot,
    MemoryError,
)
from effect.memory.buffer import PreparedValues
from effect.memory.frames import RunFrames
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from effect.runtime.max_cpu import HasMAXTaskProvider, MAXCPUProvider
from effect.runtime.shared_fork import HasTaskEnvironment
from effect.runtime.parallel import PositiveWidth
from effect.runtime.poll import PendingOperation, RunContext
from effect.scope.execution import PreparedScopedExecution
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.schema.scalar import json_i64
from effect.schema.context import ParseLimits


@fieldwise_init
struct RaceBodyError(Movable):
    var code: Int


comptime RaceEngine = PreparedWorkflowEngine[EncodedBytes, 2, 2, 4]
comptime TargetError = DurableRaceError[WorkflowError, RaceBodyError]


def target_memory(error: MemoryError) -> TargetError:
    return .engine(WorkflowError.from_memory(error))


struct RaceErrors(FailurePolicy):
    comptime E = TargetError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return target_memory(
            MemoryError(
                reason.code, reason.requested_bytes, reason.available_bytes
            )
        )

    def interruption(self) -> Self.E:
        return .engine(WorkflowError(100))

    def defect(self, var reason: Defect) -> Self.E:
        return .engine(WorkflowError(101))

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return .engine(WorkflowError(102, reason.code))

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        return .engine(WorkflowError(103))


@fieldwise_init
struct RaceGate(Movable):
    var entered: Atomic[Int64]
    var retired: Atomic[Int64]


@fieldwise_init
struct RaceEnv(
    HasMAXTaskProvider, HasMemory, HasTaskEnvironment, HasWorkflowEngine
):
    comptime Engine = RaceEngine
    comptime task_width = 2
    var frames: PreparedMemory
    var journal: Self.Engine
    var tasks: MAXCPUProvider[2]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def workflow_engine(ref self) -> ref[self] Self.Engine:
        return self.journal

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.tasks

    def task_environment(self) raises MemoryError -> Self:
        return Self(
            self.frames.try_clone(),
            self.journal.try_clone(),
            self.tasks.try_clone(),
        )


@fieldwise_init
struct RaceWork(PendingOperation):
    comptime A = Outcome[Int64, Int64]
    comptime E = FailureReason[RaceBodyError]
    var gate: SharedSlot[RaceGate]
    var number: Int64
    var failed: Bool
    var started: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if context.interrupted():
            return Outcome[Self.A, Self.E].failure(Self.E.interrupted())
        if not self.started:
            self.started = True
            _ = self.gate._unsafe_mut_pointer()[].entered.fetch_add(1)
        if self.gate.value().entered.load() < 2:
            return None
        if self.failed:
            return Outcome[Self.A, Self.E].success(Self.A.failure(self.number))
        return Outcome[Self.A, Self.E].success(Self.A.success(self.number))

    def __deinit__(deinit self):
        _ = self.gate._unsafe_mut_pointer()[].retired.fetch_add(1)

    def request_interrupt(mut self):
        pass

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .interrupted()


@fieldwise_init
struct RaceFactory(
    Movable, def() -> Effect[Outcome[Int64, Int64], RaceBodyError, RaceEnv]
):
    var frames: PreparedMemory
    var gate: SharedSlot[RaceGate]
    var number: Int64
    var failed: Bool

    def __call__(self) -> Effect[Outcome[Int64, Int64], RaceBodyError, RaceEnv]:
        try:
            var selected = EffectConstruction[RaceBodyError, RaceEnv](
                self.frames.try_clone(), race_body_memory
            )
            return .pending_reason_with_storage[
                RaceFactory, RaceWork, make_race_work
            ](
                selected,
                RaceFactory(
                    self.frames.try_clone(),
                    self.gate.try_clone(),
                    self.number,
                    self.failed,
                ),
            )
        except error:
            return .refused(error^, race_body_memory)


def race_body_memory(error: MemoryError) -> RaceBodyError:
    return RaceBodyError(error.code)


def make_race_work(
    capture: RaceFactory, mut env: RaceEnv, context: RunContext
) raises MemoryError -> RaceWork:
    return RaceWork(
        capture.gate.try_clone(), capture.number, capture.failed, False
    )


struct RaceDomain(KeyDomain):
    comptime TAG = "parallel-workflow"


def race_key(
    memory: PreparedMemory, name: StringSpan
) raises -> StableKey[RaceDomain]:
    return StableKey[RaceDomain].new(
        KeyNamespace[RaceDomain]("activities", memory), name, memory
    )


def fresh_race() raises:
    var memory = PreparedMemory(8192, 65536)
    comptime State = _State[_ErasedIdentity, EncodedBytes, 2, 2, 4]
    var engine = RaceEngine.prepare(
        PreparedMemory(1, size_of[State](), max(64, align_of[State]())),
        256,
        4096,
        4096,
    )
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var env = RaceEnv(
        memory.try_clone(), engine^, MAXCPUProvider[2](contexts^, memory)
    )
    var run = WorkflowRunId.from_stable(race_key(memory, "run"))
    var name = immutable_bytes("parallel".as_bytes(), memory)
    var definition: WorkflowDefinitionId
    try:
        definition = WorkflowDefinitionId.from_bytes(name^)
    except:
        raise Error("definition failed")
    var version: WorkflowVersion
    try:
        version = WorkflowVersion(1)
    except:
        raise Error("version failed")
    var construction = memory.try_clone()
    var registration = register[RaceEnv, WorkflowError.from_memory](
        TypedWorkflowRegistration(
            definition.try_clone(),
            version,
            immutable_bytes("v1".as_bytes(), memory),
        ),
        construction,
    )
    var starting = start[RaceEnv, WorkflowError.from_memory](
        TypedWorkflowHandle(run.try_clone(), definition.try_clone(), version),
        immutable_bytes("null".as_bytes(), memory),
        construction,
    )
    try:
        _ = registration.run(env, WorkflowPolicy()).take()
        _ = starting.run(env, WorkflowPolicy()).take()
    except:
        raise Error("run setup failed")
    var gate = (
        memory.reserve[RaceGate]()
        .initialize(RaceGate(Atomic[Int64](0), Atomic[Int64](0)))
        .share()
    )
    comptime Branch = DurableBranch[
        Int64, Int64, RaceBodyError, RaceEnv, RaceFactory
    ]
    var branches = PreparedValues[Branch](memory, 2)
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var first = WorkflowActivity[Int64, Int64].from_codecs(
        WorkflowActivityId.from_stable(race_key(memory, "first")),
        json_i64(memory),
        json_i64(memory),
        limits,
        memory,
    )
    var second = WorkflowActivity[Int64, Int64].from_codecs(
        WorkflowActivityId.from_stable(race_key(memory, "second")),
        json_i64(memory),
        json_i64(memory),
        limits,
        memory,
    )
    var left = Branch.new(
        first.try_clone(),
        RaceFactory(memory.try_clone(), gate.try_clone(), 11, False),
        memory,
    )
    var right = Branch.new(
        second.try_clone(),
        RaceFactory(memory.try_clone(), gate.try_clone(), 22, True),
        memory,
    )
    var selected = EffectConstruction[TargetError, RaceEnv](
        memory.try_clone(), target_memory
    )
    var plan = MemoryPlan(16 * 1024 * 1024)
    var cleanup_frames = PreparedMemory(256, 65536)
    var cleanup = PreparedCleanupConfig[TargetError].new(
        PreparedCleanupPool[TargetError].prepare(plan, 16, 16),
        cleanup_frames.try_clone(),
    )
    var scopes = PreparedScopePool[TargetError].prepare(
        plan, 1, PreparedScopeLimits(4, 1), memory
    )
    scopes = scopes^.with_cleanup(cleanup^)
    var execution = PreparedScopedExecution[TargetError].try_new(
        scopes, RunFrames(memory.try_clone(), cleanup_frames.try_clone())
    )
    var race = WorkflowRaceId.from_stable(race_key(memory, "race"))
    var raw_run = _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](
        run.try_clone()
    )
    var raw_race = _ErasedIdentity.from_stable[WorkflowRaceId.RoleType, 7](
        race.try_clone()
    )
    var fresh = DurableRace.first[
        Int64, Int64, RaceBodyError, RaceEnv, RaceFactory, RaceFactory
    ](
        selected,
        execution,
        run.try_clone(),
        race.try_clone(),
        ActivityAttempt(1),
        left.try_clone(),
        right.try_clone(),
    )
    var first_result: Outcome[Int64, Int64]
    try:
        first_result = fresh.run(env, RaceErrors()).take()
    except error:
        raise Error("fresh race failed", error.kind())
    assert_equal(gate.value().entered.load(), 2)
    assert_equal(gate.value().retired.load(), 2)
    var recorded: Optional[RecordedRace[RaceEngine.Key]]
    try:
        recorded = env.journal.inspect_race_now(raw_run, raw_race)
    except error:
        raise Error("winner missing", error.code)
    assert_true(Bool(recorded))
    assert_equal(recorded.value().attempt, 1)
    var replay = DurableRace.first[
        Int64, Int64, RaceBodyError, RaceEnv, RaceFactory, RaceFactory
    ](selected, execution, run^, race^, ActivityAttempt(1), left^, right^)
    var replay_result: Outcome[Int64, Int64]
    try:
        replay_result = replay.run(env, RaceErrors()).take()
    except error:
        raise Error("recorded first failed", error.kind())
    assert_equal(first_result.is_success(), replay_result.is_success())
    assert_equal(gate.value().entered.load(), 2)
    assert_equal(gate.value().retired.load(), 2)


def main() raises:
    recorded_replay()
    fresh_race()
