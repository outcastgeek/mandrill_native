"""Recorded domain outcomes replay without repeating the business factory."""
from std.testing import assert_equal, assert_true
from std.sys import size_of, align_of
from typed import Engine, Env, Policy
from effect.workflow.activity_definition import WorkflowActivity
from effect.workflow.typed_activity import (
    run_activity,
    ActivityRunError,
    ActivityAttempt,
    TypedWorkflowActivity,
)
from effect.workflow.codec import immutable_bytes
from effect.workflow.typed import (
    register,
    start,
    WorkflowRegistration,
    WorkflowHandle,
)
from effect.workflow.identity import (
    WorkflowRunId,
    WorkflowActivityId,
    WorkflowDefinitionId,
    WorkflowVersion,
)
from effect.workflow.engine import _State
from effect.workflow.types import WorkflowError
from effect.core.identity import _ErasedIdentity
from effect.core.encoded import EncodedBytes
from effect.core.computation import Effect, EffectConstruction
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.schema.scalar import json_string
from effect.schema.strings import SchemaString
from effect.schema.context import ParseLimits


@fieldwise_init
struct BodyError(Movable):
    var code: Int


comptime ErrorType = ActivityRunError[WorkflowError, BodyError]


struct Domain(KeyDomain):
    comptime TAG = "typed-activity"


struct Errors(FailurePolicy):
    comptime E = ErrorType

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return .memory(MemoryError(reason.code))

    def interruption(self) -> Self.E:
        return .input_consumed()

    def defect(self, var reason: Defect) -> Self.E:
        return .recorded_activity_mismatch()

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return .recorded_activity_mismatch()

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        return .recorded_activity_mismatch()


def body_memory(error: MemoryError) -> BodyError:
    return BodyError(error.code)


def produce(
    failed: Bool, mut env: Env
) -> Outcome[Outcome[SchemaString, SchemaString], BodyError]:
    env.calls += 1
    try:
        var text = SchemaString.from_text("recorded", env.memory())
        if failed:
            return .success(Outcome[SchemaString, SchemaString].failure(text^))
        return .success(Outcome[SchemaString, SchemaString].success(text^))
    except error:
        return .failure(BodyError(error.code))


@fieldwise_init
struct Factory(
    Movable,
    def() -> Effect[Outcome[SchemaString, SchemaString], BodyError, Env],
):
    var frames: PreparedMemory
    var failed: Bool

    def __call__(
        self,
    ) -> Effect[Outcome[SchemaString, SchemaString], BodyError, Env]:
        try:
            var memory = self.frames.try_clone()
            return Effect[
                Outcome[SchemaString, SchemaString], BodyError, Env
            ].leaf[Bool, produce, body_memory](self.failed, memory)
        except error:
            return .refused(error^, body_memory)


@fieldwise_init
struct InputFactory(
    Movable,
    def(
        SharedSlot[SchemaString],
    ) -> Effect[Outcome[SchemaString, SchemaString], BodyError, Env],
):
    var frames: PreparedMemory
    var failed: Bool

    def __call__(
        self, input: SharedSlot[SchemaString]
    ) -> Effect[Outcome[SchemaString, SchemaString], BodyError, Env]:
        try:
            var factory = Factory(
                self.frames.try_clone(),
                self.failed or input.value().as_str() != "input",
            )
            return factory()
        except error:
            return .refused(error^, body_memory)


def main() raises:
    var memory = PreparedMemory(512, 32768)
    var namespace = KeyNamespace[Domain]("run", memory)
    var key = StableKey[Domain].new(namespace, StringSpan("activity"), memory)
    var run = WorkflowRunId.from_stable(key.try_clone())
    var activity = WorkflowActivityId.from_stable(key^)
    var name = immutable_bytes("typed".as_bytes(), memory)
    var definition: WorkflowDefinitionId
    try:
        definition = WorkflowDefinitionId.from_bytes(name^)
    except error:
        raise Error("definition failed")
    var version: WorkflowVersion
    try:
        version = WorkflowVersion(UInt32(1))
    except error:
        raise Error("version failed")
    comptime State = _State[_ErasedIdentity, EncodedBytes, 2, 2, 2]
    var engine = Engine.prepare(
        PreparedMemory(1, size_of[State](), max(64, align_of[State]())),
        256,
        4096,
        256,
    )
    var env = Env(memory.try_clone(), engine^, 0)
    var frames = memory.try_clone()
    var registration = register[Env, WorkflowError.from_memory](
        WorkflowRegistration(
            definition.try_clone(),
            version,
            immutable_bytes("v1".as_bytes(), memory),
        ),
        frames,
    )
    var starting = start[Env, WorkflowError.from_memory](
        WorkflowHandle(run.try_clone(), definition^, version),
        immutable_bytes("null".as_bytes(), memory),
        frames,
    )
    try:
        _ = registration.run(env, Policy()).take()
        _ = starting.run(env, Policy()).take()
    except error:
        raise Error("run setup failed")
    var description = WorkflowActivity[SchemaString, SchemaString].from_codecs(
        activity^,
        json_string(memory),
        json_string(memory),
        ParseLimits(4096, 16, 256, 64, 16),
        memory,
    )
    var selected = EffectConstruction[ErrorType, Env](
        memory.try_clone(), ErrorType.memory
    )
    var typed = TypedWorkflowActivity[
        SchemaString, SchemaString, SchemaString, BodyError, Env, InputFactory
    ].from_codec(
        description.try_clone(),
        json_string(memory),
        InputFactory(memory.try_clone(), False),
        memory,
    )
    var first_durable = typed.call(
        run.try_clone(),
        ActivityAttempt(1),
        SchemaString.from_text("input", memory),
        selected,
    )
    var first = first_durable^._into_effect()
    var result: Outcome[SchemaString, SchemaString]
    try:
        result = first.run(env, Errors()).take()
    except:
        raise Error("activity failed")
    assert_true(result.is_success())
    var reading: SchemaString
    try:
        reading = result^.take()
    except:
        raise Error("unexpected domain failure")
    assert_true(reading.as_str() == "recorded")
    assert_equal(env.calls, 1)
    var replay_durable = typed.call(
        run.try_clone(),
        ActivityAttempt(1),
        SchemaString.from_text("input", memory),
        selected,
    )
    var replay = replay_durable^._into_effect()
    var replayed: Outcome[SchemaString, SchemaString]
    try:
        replayed = replay.run(env, Errors()).take()
    except:
        raise Error("replay failed")
    assert_true(replayed.is_success())
    assert_equal(env.calls, 1)
    var changed = typed.call(
        run.try_clone(),
        ActivityAttempt(1),
        SchemaString.from_text("changed", memory),
        selected,
    )
    var changed_effect = changed^._into_effect()
    var mismatched = False
    try:
        _ = changed_effect.run(env, Errors()).take()
    except error:
        mismatched = error.kind() == ErrorType.RecordedActivityMismatch
    assert_true(mismatched)
    assert_equal(env.calls, 1)
    var failed = run_activity[
        SchemaString, SchemaString, BodyError, Env, Factory
    ](
        description,
        run.try_clone(),
        ActivityAttempt(2),
        Factory(memory.try_clone(), True),
        selected,
    )
    var domain: Outcome[SchemaString, SchemaString]
    try:
        domain = failed.run(env, Errors()).take()
    except:
        raise Error("domain activity failed")
    assert_true(domain.is_failure())
    assert_equal(env.calls, 2)
