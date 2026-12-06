"""Typed signal bytes, logical suspension and affine durable completion."""
from std.testing import assert_equal, assert_true
from std.sys import size_of, align_of
from typed import Engine, Env, Policy
from effect.workflow.signals import RecordedSignal
from effect.workflow.durable_deferred import (
    DurableDeferred,
    DurableSignalError,
    DurableSignalWait,
)
from effect.workflow.codec import WorkflowCodecError, immutable_bytes
from effect.workflow.typed import (
    register,
    start,
    inspect,
    WorkflowRegistration,
    WorkflowHandle,
    WorkflowHead,
)
from effect.workflow.identity import (
    WorkflowRunId,
    WorkflowSignalId,
    WorkflowDefinitionId,
    WorkflowVersion,
)
from effect.workflow.engine import _State
from effect.workflow.types import WorkflowError, WorkflowStatus
from effect.core.identity import _ErasedIdentity
from effect.core.encoded import EncodedBytes
from effect.core.computation import EffectConstruction
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
)
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.memory.storage import PreparedMemory, MemoryError
from effect.schema.scalar import json_string
from effect.schema.strings import SchemaString
from effect.schema.context import ParseLimits


struct Domain(KeyDomain):
    comptime TAG = "durable-deferred"


comptime ErrorType = DurableSignalError[WorkflowError]


struct Errors(FailurePolicy):
    comptime E = ErrorType

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return .memory(MemoryError(reason.code))

    def interruption(self) -> Self.E:
        return .input_consumed()

    def defect(self, var reason: Defect) -> Self.E:
        return .recorded_signal_mismatch()

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return .recorded_signal_mismatch()

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        return .recorded_signal_mismatch()


def main() raises:
    var memory = PreparedMemory(512, 32768)
    var namespace = KeyNamespace[Domain]("signals", memory)
    var key = StableKey[Domain].new(namespace, StringSpan("run"), memory)
    var run = WorkflowRunId.from_stable(key.try_clone())
    var signal = WorkflowSignalId.from_stable(key^)
    var version: WorkflowVersion
    try:
        version = WorkflowVersion(UInt32(1))
    except error:
        raise Error("version failed")
    var definition_bytes = immutable_bytes("deferred".as_bytes(), memory)
    var definition: WorkflowDefinitionId
    try:
        definition = WorkflowDefinitionId.from_bytes(definition_bytes^)
    except error:
        raise Error("definition failed")
    comptime State = _State[_ErasedIdentity, EncodedBytes, 2, 2, 2]
    var state = PreparedMemory(1, size_of[State](), max(64, align_of[State]()))
    var engine = Engine.prepare(state, 256, 4096, 256)
    var env = Env(memory.try_clone(), engine^, 0)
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
    except error:
        raise Error("run preparation failed")
    var token = DurableDeferred[SchemaString].from_codec(
        run.try_clone(),
        signal.try_clone(),
        version,
        json_string(memory),
        ParseLimits(4096, 16, 256, 64, 16),
        memory,
    )
    var selected = EffectConstruction[ErrorType, Env](
        memory.try_clone(), ErrorType.memory
    )
    var before: Optional[SchemaString]
    try:
        before = token.inspect[Env](selected).run(env, Errors()).take()
    except error:
        raise Error("inspect failed")
    assert_true(not before)
    var waiting: DurableSignalWait[SchemaString]
    try:
        waiting = token.wait[Env](selected).run(env, Errors()).take()
    except error:
        raise Error("wait failed")
    assert_true(not waiting.is_ready())
    var head = inspect[Env, WorkflowError.from_memory](
        run.try_clone(), construction
    )
    var suspended: Optional[WorkflowHead[EncodedBytes]]
    try:
        suspended = head.run(env, Policy()).take()
    except error:
        raise Error("suspended head missing")
    assert_true(Bool(suspended))
    assert_true(suspended.value().status.is_suspended())
    var text = SchemaString.from_text("ready", memory)
    var encoded: RecordedSignal[EncodedBytes]
    try:
        encoded = token.encode(text)
    except error:
        raise Error("signal encode failed")
    var decoded: SchemaString
    try:
        decoded = token.decode(encoded)
    except error:
        raise Error("signal decode failed")
    assert_true(decoded.as_str() == "ready")
    var completion = token.complete[Env](text^, selected)
    try:
        _ = completion.run(env, Errors()).take()
    except error:
        raise Error("completion failed")
    var consumed = False
    try:
        _ = completion.run(env, Errors()).take()
    except error:
        consumed = error.kind() == ErrorType.InputConsumed
    assert_true(consumed)
    var ready: DurableSignalWait[SchemaString]
    try:
        ready = token.wait[Env](selected).run(env, Errors()).take()
    except error:
        raise Error("ready lookup failed")
    assert_true(ready.is_ready())
    var result = ready^.into_ready()
    assert_true(result.value().as_str() == "ready")
    var restored: Optional[SchemaString]
    try:
        restored = token.inspect[Env](selected).run(env, Errors()).take()
    except error:
        raise Error("completed inspection failed")
    assert_true(restored.value().as_str() == "ready")
