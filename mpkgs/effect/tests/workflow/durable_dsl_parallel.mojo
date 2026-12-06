"""Durable DSL delegates retry and MAX parallel work without lifting ordinary Effects."""
from std.utils import Variant
from std.collections import Array
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from std.sys import size_of, align_of
from max.gpu.host import DeviceContext
from typed import Policy
from effect.workflow.typed import PreparedWorkflowEngine
from effect.workflow.durable_retry import DurableRetryError, DurableRetryPolicy
from effect.workflow.durable_parallel import DurableParallelError
from effect.workflow.durable import Durable
from effect.workflow.durable_branch import DurableBranch
from effect.workflow.durable_race import DurableRaceError
from effect.workflow.activity_definition import WorkflowActivity
from effect.workflow.typed_activity import ActivityAttempt
from effect.workflow.typed import (
    register,
    start,
    WorkflowRegistration,
    WorkflowHandle,
)
from effect.workflow.codec import immutable_bytes
from effect.workflow.identity import (
    WorkflowRunId,
    WorkflowActivityId,
    WorkflowDefinitionId,
    WorkflowVersion,
    WorkflowRaceId,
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
struct BodyError(Movable):
    var code: Int


comptime Engine = PreparedWorkflowEngine[EncodedBytes, 2, 3, 8]
comptime BranchError = DurableParallelError[WorkflowError, BodyError]
comptime RetryError = DurableRetryError[WorkflowError, BodyError]
comptime RaceError = DurableRaceError[WorkflowError, BodyError]


struct TargetError(Movable):
    var arm: Variant[MemoryError, BranchError, RetryError, RaceError]

    def __init__(
        out self,
        var arm: Variant[MemoryError, BranchError, RetryError, RaceError],
    ):
        self.arm = arm^

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())


def map_branch(var error: BranchError) -> TargetError:
    return TargetError(error^)


def map_retry(var error: RetryError) -> TargetError:
    return TargetError(error^)


def map_race(var error: RaceError) -> TargetError:
    return TargetError(error^)


struct Errors(FailurePolicy):
    comptime E = TargetError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return .memory(
            MemoryError(
                reason.code, reason.requested_bytes, reason.available_bytes
            )
        )

    def interruption(self) -> Self.E:
        return .memory(MemoryError(MemoryError.Closed))

    def defect(self, var reason: Defect) -> Self.E:
        return .memory(MemoryError(MemoryError.InvalidLayout))

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return .memory(MemoryError(MemoryError.Closed))

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        return .memory(MemoryError(MemoryError.Closed))


@fieldwise_init
struct Gate(Movable):
    var entered: Atomic[Int64]
    var retired: Atomic[Int64]


@fieldwise_init
struct Env(
    HasMAXTaskProvider, HasMemory, HasTaskEnvironment, HasWorkflowEngine
):
    comptime Engine = Engine
    comptime task_width = 2
    var frames: PreparedMemory
    var engine: Self.Engine
    var tasks: MAXCPUProvider[2]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def workflow_engine(ref self) -> ref[self] Self.Engine:
        return self.engine

    def task_provider(ref self) -> ref[self] MAXCPUProvider[2]:
        return self.tasks

    def task_environment(self) raises MemoryError -> Self:
        return Self(
            self.frames.try_clone(),
            self.engine.try_clone(),
            self.tasks.try_clone(),
        )


@fieldwise_init
struct Work(PendingOperation):
    comptime A = Outcome[Int64, Int64]
    comptime E = FailureReason[BodyError]
    var gate: SharedSlot[Gate]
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
struct Factory(Movable, def() -> Effect[Outcome[Int64, Int64], BodyError, Env]):
    var frames: PreparedMemory
    var gate: SharedSlot[Gate]
    var number: Int64
    var failed: Bool

    def __call__(self) -> Effect[Outcome[Int64, Int64], BodyError, Env]:
        try:
            var selected = EffectConstruction[BodyError, Env](
                self.frames.try_clone(), body_memory
            )
            return .pending_reason_with_storage[Factory, Work, make_work](
                selected,
                Factory(
                    self.frames.try_clone(),
                    self.gate.try_clone(),
                    self.number,
                    self.failed,
                ),
            )
        except error:
            return .refused(error^, body_memory)


def body_memory(error: MemoryError) -> BodyError:
    return BodyError(error.code)


def make_work(
    capture: Factory, mut env: Env, context: RunContext
) raises MemoryError -> Work:
    return Work(capture.gate.try_clone(), capture.number, capture.failed, False)


struct Domain(KeyDomain):
    comptime TAG = "parallel-workflow"


def key(memory: PreparedMemory, name: StringSpan) raises -> StableKey[Domain]:
    return StableKey[Domain].new(
        KeyNamespace[Domain]("activities", memory), name, memory
    )


def main() raises:
    var memory = PreparedMemory(8192, 65536)
    comptime State = _State[_ErasedIdentity, EncodedBytes, 2, 3, 8]
    var engine = Engine.prepare(
        PreparedMemory(1, size_of[State](), max(64, align_of[State]())),
        256,
        4096,
        256,
    )
    var contexts: Array[DeviceContext.CPU, 2] = [
        DeviceContext.CPU(api="cpu"),
        DeviceContext.CPU(api="cpu"),
    ]
    var env = Env(
        memory.try_clone(), engine^, MAXCPUProvider[2](contexts^, memory)
    )
    var run = WorkflowRunId.from_stable(key(memory, "run"))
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
    var registration = register[Env, WorkflowError.from_memory](
        WorkflowRegistration(
            definition.try_clone(),
            version,
            immutable_bytes("v1".as_bytes(), memory),
        ),
        construction,
    )
    var starting = start[Env, WorkflowError.from_memory](
        WorkflowHandle(run.try_clone(), definition.try_clone(), version),
        immutable_bytes("null".as_bytes(), memory),
        construction,
    )
    try:
        _ = registration.run(env, Policy()).take()
        _ = starting.run(env, Policy()).take()
    except:
        raise Error("run setup failed")
    var gate = (
        memory.reserve[Gate]()
        .initialize(Gate(Atomic[Int64](0), Atomic[Int64](0)))
        .share()
    )
    comptime Branch = DurableBranch[Int64, Int64, BodyError, Env, Factory]
    var branches = PreparedValues[Branch](memory, 2)
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var first = WorkflowActivity[Int64, Int64].from_codecs(
        WorkflowActivityId.from_stable(key(memory, "first")),
        json_i64(memory),
        json_i64(memory),
        limits,
        memory,
    )
    var second = WorkflowActivity[Int64, Int64].from_codecs(
        WorkflowActivityId.from_stable(key(memory, "second")),
        json_i64(memory),
        json_i64(memory),
        limits,
        memory,
    )
    branches.append(
        Branch.new(
            first.try_clone(),
            Factory(memory.try_clone(), gate.try_clone(), 11, False),
            memory,
        )
    )
    branches.append(
        Branch.new(
            second.try_clone(),
            Factory(memory.try_clone(), gate.try_clone(), 22, True),
            memory,
        )
    )
    var selected = EffectConstruction[TargetError, Env](
        memory.try_clone(), TargetError.memory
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
    var width: PositiveWidth
    try:
        width = PositiveWidth(2)
    except:
        raise Error("width failed")
    var single_gate = (
        memory.reserve[Gate]()
        .initialize(Gate(Atomic[Int64](1), Atomic[Int64](0)))
        .share()
    )
    var single = WorkflowActivity[Int64, Int64].from_codecs(
        WorkflowActivityId.from_stable(key(memory, "single")),
        json_i64(memory),
        json_i64(memory),
        limits,
        memory,
    )
    var single_branch = Branch.new(
        single^,
        Factory(memory.try_clone(), single_gate.try_clone(), 33, False),
        memory,
    )
    var retried_once = Durable[NoneType, TargetError, Env].retry_mapped[
        Int64, Int64, BodyError, Env, Factory, TargetError
    ](
        selected,
        run.try_clone(),
        single_branch^,
        DurableRetryPolicy(2, True),
        map_retry,
    )
    var single_result: Outcome[Int64, Int64]
    try:
        single_result = retried_once^._into_effect().run(env, Errors()).take()
    except:
        raise Error("DSL retry failed")
    assert_true(single_result.is_success())
    assert_equal(single_gate.value().entered.load(), 2)
    var parallel = Durable[NoneType, TargetError, Env].parallel_mapped[
        Int64, Int64, BodyError, Env, Factory, TargetError, map_branch
    ](selected, execution, run^, ActivityAttempt(1), width, branches^)
    var results: PreparedValues[Outcome[Int64, Int64]]
    try:
        results = parallel^._into_effect().run(env, Errors()).take()
    except:
        raise Error("parallel failed")
    assert_equal(len(results), 2)
    assert_true(results.as_span()[0].is_success())
    assert_true(results.as_span()[1].is_failure())
    assert_equal(gate.value().entered.load(), 2)
    assert_equal(gate.value().retired.load(), 2)
    var retry_run = WorkflowRunId.from_stable(key(memory, "retry-run"))
    var retry_start = start[Env, WorkflowError.from_memory](
        WorkflowHandle(retry_run.try_clone(), definition.try_clone(), version),
        immutable_bytes("null".as_bytes(), memory),
        construction,
    )
    try:
        _ = retry_start.run(env, Policy()).take()
    except:
        raise Error("retry run setup failed")
    var retry_gate = (
        memory.reserve[Gate]()
        .initialize(Gate(Atomic[Int64](0), Atomic[Int64](0)))
        .share()
    )
    var retry_branches = PreparedValues[Branch](memory, 2)
    retry_branches.append(
        Branch.new(
            first^,
            Factory(memory.try_clone(), retry_gate.try_clone(), 11, False),
            memory,
        )
    )
    retry_branches.append(
        Branch.new(
            second^,
            Factory(memory.try_clone(), retry_gate.try_clone(), 22, True),
            memory,
        )
    )
    var retried = Durable[NoneType, TargetError, Env].parallel_retry_mapped[
        Int64, Int64, BodyError, Env, Factory, TargetError, map_retry
    ](
        selected,
        execution,
        retry_run^,
        width,
        DurableRetryPolicy(2, True),
        retry_branches^,
    )
    var retry_results: PreparedValues[Outcome[Int64, Int64]]
    try:
        retry_results = retried^._into_effect().run(env, Errors()).take()
    except:
        raise Error("parallel retry failed")
    assert_equal(len(retry_results), 2)
    assert_true(retry_results.as_span()[0].is_success())
    assert_true(retry_results.as_span()[1].is_failure())
    assert_equal(retry_gate.value().entered.load(), 3)
    assert_equal(retry_gate.value().retired.load(), 3)

    var race_run = WorkflowRunId.from_stable(key(memory, "race-run"))
    var race_start = start[Env, WorkflowError.from_memory](
        WorkflowHandle(race_run.try_clone(), definition^, version),
        immutable_bytes("null".as_bytes(), memory),
        construction,
    )
    try:
        _ = race_start.run(env, Policy()).take()
    except:
        raise Error("race run setup failed")
    var race_gate = (
        memory.reserve[Gate]()
        .initialize(Gate(Atomic[Int64](0), Atomic[Int64](0)))
        .share()
    )
    var left_description = WorkflowActivity[Int64, Int64].from_codecs(
        WorkflowActivityId.from_stable(key(memory, "race-left")),
        json_i64(memory),
        json_i64(memory),
        limits,
        memory,
    )
    var right_description = WorkflowActivity[Int64, Int64].from_codecs(
        WorkflowActivityId.from_stable(key(memory, "race-right")),
        json_i64(memory),
        json_i64(memory),
        limits,
        memory,
    )
    var left = Branch.new(
        left_description^,
        Factory(memory.try_clone(), race_gate.try_clone(), 41, False),
        memory,
    )
    var right = Branch.new(
        right_description^,
        Factory(memory.try_clone(), race_gate.try_clone(), 42, False),
        memory,
    )
    var race_id = WorkflowRaceId.from_stable(key(memory, "race-id"))
    var raced = Durable[NoneType, TargetError, Env].race_mapped[
        Int64, Int64, BodyError, Env, Factory, Factory, TargetError, map_race
    ](
        selected,
        execution,
        race_run^,
        race_id^,
        ActivityAttempt(1),
        left^,
        right^,
    )
    var race_result: Outcome[Int64, Int64]
    try:
        race_result = raced^._into_effect().run(env, Errors()).take()
    except:
        raise Error("DSL race failed")
    assert_true(race_result.is_success())
    assert_equal(race_gate.value().retired.load(), 2)


# Concrete ordinary-error entries accept the caller's selected construction
# policies directly; the DSL does not invent an engine/body error from memory.
@export
def canonical_retry(
    construction: EffectConstruction[RetryError, Env],
    var run: WorkflowRunId,
    var branch: DurableBranch[Int64, Int64, BodyError, Env, Factory],
    policy: DurableRetryPolicy,
) -> Durable[Outcome[Int64, Int64], RetryError, Env]:
    return Durable[NoneType, TargetError, Env].retry[
        Int64, Int64, BodyError, Env, Factory
    ](construction, run^, branch^, policy)


@export
def canonical_parallel(
    construction: EffectConstruction[BranchError, Env],
    execution: PreparedScopedExecution[BranchError],
    var run: WorkflowRunId,
    attempt: ActivityAttempt,
    width: PositiveWidth,
    var branches: PreparedValues[
        DurableBranch[Int64, Int64, BodyError, Env, Factory]
    ],
) -> Durable[PreparedValues[Outcome[Int64, Int64]], BranchError, Env]:
    return Durable[NoneType, TargetError, Env].parallel[
        Int64, Int64, BodyError, Env, Factory
    ](construction, execution, run^, attempt, width, branches^)


@export
def canonical_parallel_retry(
    construction: EffectConstruction[RetryError, Env],
    execution: PreparedScopedExecution[RetryError],
    var run: WorkflowRunId,
    width: PositiveWidth,
    policy: DurableRetryPolicy,
    var branches: PreparedValues[
        DurableBranch[Int64, Int64, BodyError, Env, Factory]
    ],
) -> Durable[PreparedValues[Outcome[Int64, Int64]], RetryError, Env]:
    return Durable[NoneType, TargetError, Env].parallel_retry[
        Int64, Int64, BodyError, Env, Factory
    ](construction, execution, run^, width, policy, branches^)


@export
def canonical_race(
    construction: EffectConstruction[RaceError, Env],
    execution: PreparedScopedExecution[RaceError],
    var run: WorkflowRunId,
    var race: WorkflowRaceId,
    attempt: ActivityAttempt,
    var left: DurableBranch[Int64, Int64, BodyError, Env, Factory],
    var right: DurableBranch[Int64, Int64, BodyError, Env, Factory],
) -> Durable[Outcome[Int64, Int64], RaceError, Env]:
    return Durable[NoneType, TargetError, Env].race[
        Int64, Int64, BodyError, Env, Factory, Factory
    ](construction, execution, run^, race^, attempt, left^, right^)
