"""Canonical workflow JSON boundaries over existing Schema and selected R bytes."""
from std.utils import Variant
from std.sys import size_of
from ..schema.json import JsonValue, JsonParser
from ..schema.context import (
    ParseLimits,
    ParsePolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from ..schema.issue import SchemaIssue, SchemaIssueKind
from ..schema.validation import check_json_limits
from ..schema.owned_writer import JsonWriter
from ..schema.writer import JsonWriterPolicy
from ..core.encoded import EncodedBytes
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..encoding.bytes import PreparedBytePool, ByteBuffer
from ..memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    MemoryError,
    _checked_add,
)


@fieldwise_init
struct _Schema(Movable):
    var issue: SchemaIssue


@fieldwise_init
struct _Malformed(Movable):
    var issue: SchemaIssue


@fieldwise_init
struct _Bytes(Movable):
    pass


@fieldwise_init
struct _Identity(Movable):
    pass


@fieldwise_init
struct _Version(Movable):
    pass


struct WorkflowCodecError(Movable, UnsafeAuditedCapture):
    comptime Arm = Variant[_Schema, _Malformed, _Bytes, _Identity, _Version]
    comptime Schema = 1
    comptime MalformedJson = 2
    comptime ByteLimitExceeded = 3
    comptime IdentityMismatch = 4
    comptime VersionMismatch = 5
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SchemaIssue]()

    @staticmethod
    def schema(var issue: SchemaIssue) -> Self:
        return Self(_Schema(issue^))

    @staticmethod
    def malformed_json(var issue: SchemaIssue) -> Self:
        return Self(_Malformed(issue^))

    @staticmethod
    def byte_limit_exceeded() -> Self:
        return Self(_Bytes())

    @staticmethod
    def identity_mismatch() -> Self:
        return Self(_Identity())

    @staticmethod
    def version_mismatch() -> Self:
        return Self(_Version())

    def kind(self) -> Int:
        if self._arm.isa[_Schema]():
            return Self.Schema
        if self._arm.isa[_Malformed]():
            return Self.MalformedJson
        if self._arm.isa[_Bytes]():
            return Self.ByteLimitExceeded
        if self._arm.isa[_Identity]():
            return Self.IdentityMismatch
        return Self.VersionMismatch

    def with_issue[
        B: Movable & Deinitable, F: def(SchemaIssue) -> B
    ](self, inspect: F) -> Optional[B]:
        if self._arm.isa[_Schema]():
            return inspect(self._arm[_Schema].issue)
        if self._arm.isa[_Malformed]():
            return inspect(self._arm[_Malformed].issue)
        return None


struct _EncodedCells:
    pass


def immutable_bytes(
    bytes: Span[mut=False, UInt8, _], controls: PreparedMemory
) raises MemoryError -> EncodedBytes:
    """Freeze a copied prefix in the existing counted byte owner, using only R.
    """
    var shape = Partition[_EncodedCells](1, size_of[ByteBuffer]())
    var plan = MemoryPlan(
        _checked_add(PreparedMemory.storage_bytes(0, 0), shape.storage_bytes()),
        backing=controls,
    )
    var pool = PreparedBytePool(
        plan.partition(shape), controls, controls, len(bytes)
    )
    var output = pool.checkout()
    output.extend(bytes)
    return EncodedBytes(output^.share(controls))


def encode_json(
    value: JsonValue, limits: ParseLimits, controls: PreparedMemory
) raises WorkflowCodecError -> EncodedBytes:
    var bytes: EncodingBytes
    try:
        check_json_limits(
            value,
            ParsePolicy(
                limits,
                SchemaErrorMode.first(),
                UnknownFields.reject(),
                DuplicateFields.reject(),
            ),
        )
        var writer = JsonWriter.new(
            JsonWriterPolicy(limits.bytes, limits.depth), controls
        )
        writer.tree(value)
        bytes = writer^.finish()
    except issue:
        raise WorkflowCodecError.schema(issue^)
    try:
        return immutable_bytes(bytes.as_slice(), controls)
    except error:
        raise WorkflowCodecError.schema(SchemaIssue.backing(error))


def decode_json(
    bytes: Span[mut=False, UInt8, _],
    limits: ParseLimits,
    controls: PreparedMemory,
) raises WorkflowCodecError -> JsonValue:
    if len(bytes) > limits.bytes:
        raise WorkflowCodecError.byte_limit_exceeded()
    var parser: JsonParser
    try:
        parser = JsonParser(controls)
    except error:
        raise WorkflowCodecError.schema(SchemaIssue.backing(error))
    try:
        return parser.parse(
            bytes,
            ParsePolicy(
                limits,
                SchemaErrorMode.first(),
                UnknownFields.reject(),
                DuplicateFields.reject(),
            ),
        )
    except issue:
        if issue.kind == SchemaIssueKind.invalid_json:
            raise WorkflowCodecError.malformed_json(issue^)
        raise WorkflowCodecError.schema(issue^)


from ..encoding.owned import EncodingBytes
from ..schema.codec_parts.boxed import BoxedPureCodec
from .types import EncodedWorkflowOutcome


def encode_outcome[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    outcome: Outcome[A, E],
    success: BoxedPureCodec[A, JsonValue],
    error: BoxedPureCodec[E, JsonValue],
    limits: ParseLimits,
    controls: PreparedMemory,
) raises WorkflowCodecError -> EncodedWorkflowOutcome[EncodedBytes]:
    def encode_success(value: A) {success} -> Outcome[JsonValue, SchemaIssue]:
        try:
            return .success(success.encode_ref(value))
        except issue:
            return .failure(issue^)

    def encode_error(value: E) {error} -> Outcome[JsonValue, SchemaIssue]:
        try:
            return .success(error.encode_ref(value))
        except issue:
            return .failure(issue^)

    var encoded = outcome.visit(encode_success, encode_error)
    var value: JsonValue
    try:
        value = encoded^.take()
    except issue:
        raise WorkflowCodecError.schema(issue^)
    var payload = encode_json(value, limits, controls)
    return EncodedWorkflowOutcome[EncodedBytes](
        EncodedWorkflowOutcome[EncodedBytes]
        .Succeeded if outcome.is_success() else EncodedWorkflowOutcome[
            EncodedBytes
        ]
        .Failed,
        payload^,
    )


def decode_outcome[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    recorded: EncodedWorkflowOutcome[EncodedBytes],
    success: BoxedPureCodec[A, JsonValue],
    error: BoxedPureCodec[E, JsonValue],
    limits: ParseLimits,
    controls: PreparedMemory,
) raises WorkflowCodecError -> Outcome[A, E]:
    var value = decode_json(recorded.payload.as_span(), limits, controls)
    try:
        if recorded.kind == EncodedWorkflowOutcome[EncodedBytes].Succeeded:
            return .success(success.decode_ref(value))
        return .failure(error.decode_ref(value))
    except issue:
        raise WorkflowCodecError.schema(issue^)
