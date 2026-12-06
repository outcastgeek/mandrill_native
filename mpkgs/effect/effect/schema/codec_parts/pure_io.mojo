"""Pure parse/write conveniences over canonical ordinary R-owned JSON services."""
from std.collections.string import StringSpan
from std.builtin.rebind import rebind
from ..codec import RawPureCodec, ReusablePureCodec
from ..ast import HasSchemaAst
from ..json import JsonValue, JsonParser, _validate_utf8
from ..context import ParseContext, ParsePolicy
from ..validation import check_prepared_json
from ..owned_writer import JsonWriter
from ..writer_state import JsonWriterPolicy
from ..issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ...encoding.owned import EncodingBytes
from ...memory.storage import PreparedMemory


def parse_pure_utf8[
    C: RawPureCodec & HasSchemaAst
](
    codec: C,
    bytes: Span[mut=False, UInt8, _],
    policy: ParsePolicy,
    memory: PreparedMemory,
) raises SchemaIssue -> C.A where (C.Encoded == JsonValue):
    codec.ast().prepare(policy.limits, memory)
    _validate_utf8(bytes)
    var parser: JsonParser
    try:
        parser = JsonParser(memory)
    except error:
        raise SchemaIssue.backing(error)
    var encoded = parser.parse(bytes, policy)
    var context: Optional[ParseContext] = None
    return codec.decode_callback_ref(rebind[C.Encoded](encoded), context)


def parse_pure_str[
    C: RawPureCodec & HasSchemaAst
](
    codec: C, text: StringSpan, policy: ParsePolicy, memory: PreparedMemory
) raises SchemaIssue -> C.A where (C.Encoded == JsonValue):
    codec.ast().prepare(policy.limits, memory)
    var parser: JsonParser
    try:
        parser = JsonParser(memory)
    except error:
        raise SchemaIssue.backing(error)
    var encoded = parser.parse(text.as_bytes(), policy)
    var context: Optional[ParseContext] = None
    return codec.decode_callback_ref(rebind[C.Encoded](encoded), context)


def parse_pure_str_in[
    C: RawPureCodec & HasSchemaAst
](
    codec: C,
    text: StringSpan,
    mut context: ParseContext,
    memory: PreparedMemory,
) raises SchemaIssue -> C.A where (C.Encoded == JsonValue):
    codec.ast().prepare(context.policy.limits, memory)
    var parser: JsonParser
    try:
        parser = JsonParser(memory)
    except error:
        raise SchemaIssue.backing(error)
    var encoded = parser.parse(text.as_bytes(), context.policy)
    check_prepared_json(encoded, context)
    return codec.decode(rebind[C.Encoded](encoded), context)


def write_pure[
    C: ReusablePureCodec
](
    codec: C, value: C.A, policy: JsonWriterPolicy, memory: PreparedMemory
) raises SchemaIssue -> EncodingBytes:
    if not codec.has_writer():
        var issue = SchemaIssue(SchemaIssueKind.unsupported_representation)
        issue.detail = IssueSegment.field("direct_json_writer")
        raise issue^
    var writer = JsonWriter.new(policy, memory)
    codec.write_json_ref(value, writer)
    return writer^.finish()
