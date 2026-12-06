"""Recorded domain retries stop at the bound and replay without rerunning bodies."""
from std.testing import assert_true, assert_equal
from std.sys import size_of, align_of
from std.os import abort
from std.utils import Variant
from typed import Engine, Env, Policy
from typed_activity import Factory, BodyError
from effect.workflow.durable_branch import DurableBranch
from effect.workflow.durable_retry import (
    DurableRetry,
    DurableRetryPolicy,
    DurableRetryError,
)
from effect.workflow.activity_definition import WorkflowActivity
from effect.workflow.identity import (
    WorkflowRunId,
    WorkflowActivityId,
    WorkflowDefinitionId,
    WorkflowVersion,
)
from effect.workflow.typed import (
    register,
    start,
    WorkflowRegistration,
    WorkflowHandle,
)
from effect.workflow.codec import immutable_bytes
from effect.workflow.types import WorkflowError
from effect.workflow.engine import _State
from effect.core.computation import EffectConstruction
from effect.core.outcome import Outcome
from effect.core.identity import _ErasedIdentity
from effect.core.encoded import EncodedBytes
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.memory.storage import PreparedMemory, MemoryError
from effect.schema.scalar import json_string
from effect.schema.strings import SchemaString
from effect.schema.context import ParseLimits


struct Domain(KeyDomain):
    comptime TAG = "durable-retry"


comptime RetryError = DurableRetryError[WorkflowError, BodyError]


def unexpected_capacity(error: MemoryError) -> RetryError:
    abort()


struct TargetError(Movable):
    var _arm: Variant[MemoryError, RetryError]

    def __init__(out self, var arm: Variant[MemoryError, RetryError]):
        self._arm = arm^

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    @staticmethod
    def retry(var error: RetryError) -> Self:
        return Self(error^)


def main() raises:
    var memory = PreparedMemory(1024, 65536)
    var namespace = KeyNamespace[Domain]("retry", memory)
    var key = StableKey[Domain].new(namespace, StringSpan("run"), memory)
    var run = WorkflowRunId.from_stable(key.try_clone())
    var activity = WorkflowActivityId.from_stable(key^)
    var definition: WorkflowDefinitionId
    var name = immutable_bytes("retry".as_bytes(), memory)
    try:
        definition = WorkflowDefinitionId.from_bytes(name^)
    except error:
        raise Error("expected definition")
    var version: WorkflowVersion
    try:
        version = WorkflowVersion(1)
    except error:
        raise Error("expected version")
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
        raise Error("expected run setup")
    var description = WorkflowActivity[SchemaString, SchemaString].from_codecs(
        activity^,
        json_string(memory),
        json_string(memory),
        ParseLimits(4096, 16, 256, 64, 16),
        memory,
    )
    var branch = DurableBranch[
        SchemaString, SchemaString, BodyError, Env, Factory
    ].new(description^, Factory(memory.try_clone(), True), memory)
    var construction = EffectConstruction[RetryError, Env](
        memory.try_clone(), unexpected_capacity
    )
    var retry = DurableRetry.run[
        SchemaString, SchemaString, BodyError, Env, Factory
    ](
        run.try_clone(),
        branch.try_clone(),
        DurableRetryPolicy(2, True),
        construction,
    )
    assert_equal(env.calls, 0)
    var result: Outcome[SchemaString, SchemaString]
    try:
        result = retry._unsafe_run_exit(env).take()
    except reason:
        raise Error("expected terminal domain outcome")
    assert_true(result.is_failure())
    assert_equal(env.calls, 2)
    var target = EffectConstruction[TargetError, Env](
        memory.try_clone(), TargetError.memory
    )
    var mapped = DurableRetry.run_mapped[
        SchemaString, SchemaString, BodyError, Env, Factory, TargetError
    ](
        run.try_clone(),
        branch.try_clone(),
        DurableRetryPolicy(2, True),
        target,
        TargetError.retry,
    )
    try:
        result = mapped._unsafe_run_exit(env).take()
    except reason:
        raise Error("expected target-mapped domain replay")
    assert_true(result.is_failure())
    assert_equal(env.calls, 2)
    var replay = DurableRetry.run[
        SchemaString, SchemaString, BodyError, Env, Factory
    ](run^, branch^, DurableRetryPolicy(2, True), construction)
    try:
        result = replay._unsafe_run_exit(env).take()
    except reason:
        raise Error("expected recorded domain replay")
    assert_true(result.is_failure())
    assert_equal(env.calls, 2)
