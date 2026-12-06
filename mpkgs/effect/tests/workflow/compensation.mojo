"""Permanent compensation owner/codec specialization source; never run in source phase."""
from effect.workflow.compensation import (
    WorkflowCompensation,
    CompensationRunError,
    CompensatedFailure,
)
from effect.workflow.codec import WorkflowCodecError
from effect.workflow.types import EncodedWorkflowOutcome
from effect.core.encoded import EncodedBytes
from effect.core.outcome import Outcome
from effect.memory.storage import PreparedMemory


@fieldwise_init
struct Payload(Movable):
    var value: Int


# Both payload roles are move-only; no Copyable witness is required.
def ownership():
    var body = CompensationRunError[Payload, Payload].body(Payload(3))
    var retained = CompensatedFailure[
        Payload, Payload, Payload, Payload
    ].original_and_execution(Payload(7), body^)
    _ = retained^.into_parts()
    var interrupted = CompensatedFailure[
        Payload, Payload, Payload, Payload
    ].original_and_interruption(Payload(9))
    _ = interrupted^.into_parts()
    var mismatch = CompensationRunError[
        Payload, Payload
    ].recorded_compensation_mismatch()
    assert mismatch.kind() == 4


def codec_roundtrip(
    definition: WorkflowCompensation[Int64, Bool], memory: PreparedMemory
) raises WorkflowCodecError:
    var value = Outcome[Int64, Bool].success(42)
    var encoded = definition.encode(value, memory)
    var replay = definition.decode(encoded, memory)
    assert replay.is_success()
    var failed = Outcome[Int64, Bool].failure(False)
    var failure_record = definition.encode(failed, memory)
    var domain = definition.decode(failure_record, memory)
    assert domain.is_failure()


def main() raises:
    ownership()
    concrete()


from typed import Env, Engine, App, Payloads
from effect.workflow.identity import (
    WorkflowRunId,
    WorkflowDefinitionId,
    WorkflowDeadlineId,
    WorkflowSignalId,
    WorkflowActivityId,
    WorkflowCompensationId,
    WorkflowVersion,
)
from effect.workflow.compensation import run as compensation_run
from effect.workflow.codec import WorkflowCodecError
from effect.schema import SchemaIssue, ParseLimits, JsonValue
from effect.schema.scalar import json_i64, json_bool
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.core.computation import Effect
from effect.workflow.types import WorkflowError
from effect.data.primary_key import StableKey
from effect.encoding.bytes import ByteBuffer, PreparedBytePool
from effect.memory.storage import Region, RegionKey, MemoryError
from std.sys import size_of

comptime RunError = CompensationRunError[WorkflowError, Payload]


def capacity(error: MemoryError) -> RunError:
    return RunError.codec(WorkflowCodecError.schema(SchemaIssue.backing(error)))


@fieldwise_init
struct Body(
    Movable,
    def(
        var WorkflowCompensationId,
    ) -> Effect[Outcome[Int64, Bool], Payload, Env],
):
    def __call__(
        self, var identity: WorkflowCompensationId
    ) -> Effect[Outcome[Int64, Bool], Payload, Env]:
        return Effect[Outcome[Int64, Bool], Payload, Env].refused(
            MemoryError(MemoryError.NoSlot), body_memory
        )


def body_memory(error: MemoryError) -> Payload:
    return Payload(error.code)


def concrete() raises:
    var key_memory = PreparedMemory(8, 256)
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
    var state = PreparedMemory(1, 8192)
    var engine = Engine.prepare(state, 128, 32, 128)
    var env = Env(PreparedMemory(16, 4096), engine.try_clone(), 0)
    var construction = PreparedMemory(32, 4096)
    var compensation_key = WorkflowCompensationId.from_stable(
        StableKey[App].from_encoded(Span(encoded).as_imm(), key_memory)
    )
    var codecs = PreparedMemory(128, 4096)
    var success = BoxedPureCodec[Int64, JsonValue].from_codec(
        json_i64(codecs), codecs
    )
    var failure = BoxedPureCodec[Bool, JsonValue].from_codec(
        json_bool(codecs), codecs
    )
    var limits = ParseLimits(1024, 32, 128, 32, 8)
    var descriptor: WorkflowCompensation[Int64, Bool]
    try:
        descriptor = WorkflowCompensation[Int64, Bool](
            compensation_key^, UInt32(1), success^, failure^, limits
        )
    except error:
        raise Error("compensation definition")
    try:
        codec_roundtrip(descriptor, codecs)
    except error:
        raise Error("compensation codec")
    var first = descriptor.try_clone()
    var cold = first.run[Payload, Env, Body, capacity](
        run.try_clone(), Body(), construction
    )
    var recovered = descriptor.on_failure[
        Payload, Payload, Env, Body, capacity, failure_capacity
    ](Payload(42), run.try_clone(), Body(), construction)
    _ = recovered^
    _ = cold^


comptime Failed = CompensatedFailure[Payload, Bool, WorkflowError, Payload]


def failure_capacity(error: MemoryError) -> Failed:
    return Failed.original_and_execution(Payload(0), capacity(error))
