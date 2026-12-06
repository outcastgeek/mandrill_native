"""Prepared JSON record output with the Rust transactional LF boundary."""
from .bytes import PreparedBytes
from .owned import EncodingBytes
from .ndjson import NdjsonPolicy, NdjsonError
from ..schema.json import JsonValue
from ..schema.context import ParseContext
from ..schema.writer import PreparedJsonWriterPool, write_json
from ..schema.issue import SchemaIssue, SchemaIssueKind
from ..memory.storage import MemoryError, _checked_add
from ..memory.storage import PreparedMemory


@fieldwise_init
struct NdjsonEncodeError(Movable, Writable):
    var kind: Int
    var framing: Optional[NdjsonError]
    var memory: Optional[MemoryError]
    var schema: Optional[SchemaIssue]

    comptime Framing = 1
    comptime Memory = 2
    comptime Json = 3


def _ordinary_issue(var issue: SchemaIssue, maximum: Int) -> NdjsonEncodeError:
    if issue.kind == SchemaIssueKind.byte_limit:
        return NdjsonEncodeError(
            NdjsonEncodeError.Framing,
            NdjsonError.framing(
                NdjsonError.line_too_long, maximum, issue.actual
            ),
            None,
            None,
        )
    if issue.kind == SchemaIssueKind.memory_refused and issue.memory:
        return NdjsonEncodeError(
            NdjsonEncodeError.Memory, None, issue.memory.take(), None
        )
    return NdjsonEncodeError(NdjsonEncodeError.Json, None, None, issue^)


def encode_ndjson(
    value: JsonValue, policy: NdjsonPolicy, memory: PreparedMemory
) raises NdjsonEncodeError -> EncodingBytes:
    var output: EncodingBytes
    try:
        output = EncodingBytes(memory)
    except error:
        raise NdjsonEncodeError(NdjsonEncodeError.Memory, None, error^, None)
    try:
        write_json(value, output, memory, policy.maximum_line)
    except issue:
        raise _ordinary_issue(issue^, policy.maximum_line)
    try:
        output.append(UInt8(10))
    except error:
        raise NdjsonEncodeError(NdjsonEncodeError.Memory, None, error^, None)
    return output^


def encode_ndjson(
    value: JsonValue,
    policy: NdjsonPolicy,
    memory: PreparedMemory,
    writers: PreparedJsonWriterPool,
    context: ParseContext,
) raises NdjsonEncodeError -> EncodingBytes:
    var output: EncodingBytes
    var current: ParseContext
    try:
        output = EncodingBytes(memory)
        current = context.fresh()
    except error:
        raise NdjsonEncodeError(NdjsonEncodeError.Memory, None, error^, None)
    current.policy.limits.bytes = policy.maximum_line
    try:
        writers.write_into(value, output, current)
    except issue:
        if issue.kind == SchemaIssueKind.byte_limit:
            raise NdjsonEncodeError(
                NdjsonEncodeError.Framing,
                NdjsonError.framing(
                    NdjsonError.line_too_long, policy.maximum_line, issue.actual
                ),
                None,
                None,
            )
        if issue.kind == SchemaIssueKind.memory_refused and issue.memory:
            raise NdjsonEncodeError(
                NdjsonEncodeError.Memory, None, issue.memory.take(), None
            )
        raise NdjsonEncodeError(NdjsonEncodeError.Json, None, None, issue^)
    try:
        output.append(UInt8(10))
    except error:
        raise NdjsonEncodeError(NdjsonEncodeError.Memory, None, error^, None)
    return output^


@fieldwise_init
struct PreparedNdjsonEncodeError(Movable, Writable):
    var kind: Int
    var framing: Optional[NdjsonError]
    var memory: Optional[MemoryError]
    var schema: Optional[SchemaIssue]

    comptime Framing = 1
    comptime Memory = 2
    comptime Schema = 3

    @staticmethod
    def from_schema(var issue: SchemaIssue) -> Self:
        if issue.kind == SchemaIssueKind.memory_refused and issue.memory:
            return Self(Self.Memory, None, issue.memory.take(), None)
        return Self(Self.Schema, None, None, issue^)


def encode_prepared_ndjson_into(
    value: JsonValue,
    mut output: PreparedBytes,
    writers: PreparedJsonWriterPool,
    policy: NdjsonPolicy,
    context: ParseContext,
) raises PreparedNdjsonEncodeError:
    # Admit and completely serialize the record before touching the destination.
    # LF is excluded from maximum_line, regardless of input newline policy.
    var record: PreparedBytes
    var current: ParseContext
    try:
        current = context.fresh()
    except error:
        raise PreparedNdjsonEncodeError(
            PreparedNdjsonEncodeError.Memory, None, error^, None
        )
    current.policy.limits.bytes = policy.maximum_line
    try:
        record = writers.write(value, current)
    except issue:
        if issue.kind == SchemaIssueKind.byte_limit:
            raise PreparedNdjsonEncodeError(
                PreparedNdjsonEncodeError.Framing,
                NdjsonError.framing(
                    NdjsonError.line_too_long, policy.maximum_line, issue.actual
                ),
                None,
                None,
            )
        raise PreparedNdjsonEncodeError.from_schema(issue^)
    var total: Int
    try:
        total = _checked_add(_checked_add(len(output), len(record)), 1)
    except:
        raise PreparedNdjsonEncodeError(
            PreparedNdjsonEncodeError.Framing,
            NdjsonError.framing(NdjsonError.length_overflow),
            None,
            None,
        )
    if total > output.capacity():
        raise PreparedNdjsonEncodeError(
            PreparedNdjsonEncodeError.Memory,
            None,
            MemoryError(MemoryError.ValueTooLarge, total, output.capacity()),
            None,
        )
    var start = len(output)
    try:
        output.extend(record.as_span())
        output.append(UInt8(10))
    except error:
        # The preflight proves capacity; rollback still retains the contract if
        # a checked storage operation reports a typed failure.
        try:
            output.truncate(start)
        except:
            pass
        raise PreparedNdjsonEncodeError(
            PreparedNdjsonEncodeError.Memory, None, error^, None
        )
