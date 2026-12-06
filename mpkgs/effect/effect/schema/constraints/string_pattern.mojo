"""Prefix/contains/suffix/exact constraints preserve the source pattern algebra."""
from ..ast_text import SchemaText
from ..ast import StringPattern, SchemaAst, SchemaShape, HasSchemaAst
from ..scalar import ScalarCodec, _String, json_string
from ..codec import (
    UnconfiguredValidatingCodec,
    RawPureCodec,
    WritingCodec,
    EquivalenceCodec,
    JsonWritingCodec,
)
from ..json import JsonValue, PreparedJsonString, PreparedJsonParserPool
from ..writer import PreparedJsonWriterPool
from ..owned_writer import JsonWriter
from ..context import ParseContext
from ..issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ...encoding.bytes import PreparedBytes, SharedPreparedBytes
from ...memory.storage import MemoryError
from std.collections.string import StringSpan


def _check_pattern(
    pattern: StringPattern,
    issue_code: SchemaText,
    text: Span[mut=False, UInt8, _],
) raises SchemaIssue:
    if not pattern.matches(text):
        var issue = SchemaIssue(SchemaIssueKind.invalid_value)
        var code: SchemaText
        try:
            code = issue_code.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        issue.detail = IssueSegment.from_schema_text(0, code^)
        raise issue^


@fieldwise_init
struct StringPatternCodec(
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
):
    comptime A = PreparedJsonString
    comptime Encoded = JsonValue
    var source: ScalarCodec[_String]
    var pattern: StringPattern
    var issue_code: SchemaText
    var _ast: SchemaAst

    def try_clone(self) raises MemoryError -> Self:
        var pattern: StringPattern
        try:
            pattern = self.pattern.try_clone()
        except issue:
            if issue.memory:
                raise issue.memory.take()
            raise MemoryError(MemoryError.InvalidLayout)
        return Self(
            self.source.try_clone(),
            pattern^,
            self.issue_code.try_clone(),
            self._ast.try_clone(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def _check(self, value: Self.A) raises SchemaIssue:
        _check_pattern(self.pattern, self.issue_code, value.as_span())

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        var result = self.source.decode_unconfigured(value)
        self._check(result)
        return result^

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        self._check(value)
        return self.source.encode_unconfigured(value)

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        self._check(value)

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self._decode_configured(value, context)

    def _decode_configured(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        var child = context.descend()
        var result = self.source.decode(value, child)
        self._check(result)
        return result^

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        if context:
            return self._decode_configured(value, context.value())
        return self.decode_unconfigured(value)

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self._encode_configured(value, context)

    def _encode_configured(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        self._check(value)
        var child = context.descend()
        return self.source.encode(value, child)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        if context:
            return self._encode_configured(value, context.value())
        return self.encode_unconfigured(value)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        self.source.validate(value, context)
        self._check(value)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self.source.validate_callback_ref(value, context)
        self._check(value)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        self._check(value)
        self.source.write(value, output, context)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        self._check(value)
        self.source.write_into(value, writer)


def json_string_pattern(
    var pattern: StringPattern,
    var issue_code: SchemaText,
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
) raises SchemaIssue -> StringPatternCodec:
    if len(issue_code.as_span()) == 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    try:
        _ = StringSpan(from_utf8=issue_code.as_span())
    except:
        raise SchemaIssue(SchemaIssueKind.invalid_utf8)
    # Validate the retained diagnostic text before any codec callback is used.
    var code: SchemaText
    try:
        code = issue_code.try_clone()
    except error:
        raise SchemaIssue.backing(error)
    _ = IssueSegment.from_schema_text(0, code^)
    var source: ScalarCodec[_String]
    try:
        source = json_string(parser, writers)
    except error:
        raise SchemaIssue.backing(error)
    var ast_source: SchemaAst
    try:
        ast_source = source.ast().try_clone()
    except error:
        raise SchemaIssue.backing(error)
    var metadata = pattern.try_clone()
    var ast = SchemaAst.new(
        SchemaShape.string_pattern(ast_source^, metadata^, parser._controls),
        parser._controls,
    )
    return StringPatternCodec(source^, pattern^, issue_code^, ast^)


from ..strings import SchemaString, OwnedStringCodec, json_owned_string
from ...memory.storage import PreparedMemory


@fieldwise_init
struct OwnedStringPatternCodec(
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
):
    comptime A = SchemaString
    comptime Encoded = JsonValue
    var source: OwnedStringCodec
    var pattern: StringPattern
    var issue_code: SchemaText
    var _ast: SchemaAst

    def try_clone(self) raises MemoryError -> Self:
        var pattern: StringPattern
        try:
            pattern = self.pattern.try_clone()
        except issue:
            if issue.memory:
                raise issue.memory.take()
            raise MemoryError(MemoryError.InvalidLayout)
        return Self(
            self.source.try_clone(),
            pattern^,
            self.issue_code.try_clone(),
            self._ast.try_clone(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def _check(self, value: SchemaString) raises SchemaIssue:
        _check_pattern(self.pattern, self.issue_code, value.as_span())

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> SchemaString:
        var result = self.source.decode_unconfigured(value)
        self._check(result)
        return result^

    def encode_unconfigured(
        self, value: SchemaString
    ) raises SchemaIssue -> JsonValue:
        self._check(value)
        return self.source.encode_unconfigured(value)

    def validate_unconfigured(self, value: SchemaString) raises SchemaIssue:
        self._check(value)

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> SchemaString:
        context.visit()
        return self._decode_configured(value, context)

    def _decode_configured(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> SchemaString:
        var child = context.descend()
        var result = self.source.decode(value, child)
        self._check(result)
        return result^

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> SchemaString:
        if context:
            return self._decode_configured(value, context.value())
        return self.decode_unconfigured(value)

    def encode(
        self, value: SchemaString, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self._encode_configured(value, context)

    def _encode_configured(
        self, value: SchemaString, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        self._check(value)
        var child = context.descend()
        return self.source.encode(value, child)

    def encode_callback_ref(
        self, value: SchemaString, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        if context:
            return self._encode_configured(value, context.value())
        return self.encode_unconfigured(value)

    def validate(
        self, value: SchemaString, mut context: ParseContext
    ) raises SchemaIssue:
        self.source.validate(value, context)
        self._check(value)

    def validate_callback_ref(
        self, value: SchemaString, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self.source.validate_callback_ref(value, context)
        self._check(value)

    def write(
        self,
        value: SchemaString,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        self._check(value)
        self.source.write(value, output, context)

    def write_into(
        self, value: SchemaString, mut writer: JsonWriter
    ) raises SchemaIssue:
        self._check(value)
        self.source.write_into(value, writer)


def json_string_pattern(
    var pattern: StringPattern,
    var issue_code: SchemaText,
    memory: PreparedMemory,
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
) raises SchemaIssue -> OwnedStringPatternCodec:
    return json_string_pattern(pattern^, issue_code^, memory)


def json_string_pattern(
    var pattern: StringPattern,
    var issue_code: SchemaText,
    memory: PreparedMemory,
) raises SchemaIssue -> OwnedStringPatternCodec:
    if len(issue_code.as_span()) == 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    try:
        _ = StringSpan(from_utf8=issue_code.as_span())
    except:
        raise SchemaIssue(SchemaIssueKind.invalid_utf8)
    var code: SchemaText
    try:
        code = issue_code.try_clone()
    except error:
        raise SchemaIssue.backing(error)
    _ = IssueSegment.from_schema_text(0, code^)
    var source = json_owned_string(memory)
    var ast_source: SchemaAst
    try:
        ast_source = source.ast().try_clone()
    except error:
        raise SchemaIssue.backing(error)
    var metadata = pattern.try_clone()
    var ast = SchemaAst.new(
        SchemaShape.string_pattern(ast_source^, metadata^, memory), memory
    )
    return OwnedStringPatternCodec(source^, pattern^, issue_code^, ast^)


def json_string_pattern(
    var pattern: StringPattern, issue_code: StringSpan, memory: PreparedMemory
) raises SchemaIssue -> OwnedStringPatternCodec:
    if len(issue_code.as_bytes()) == 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var retained: SchemaText
    try:
        retained = SchemaText.from_text(issue_code, memory)
    except error:
        raise SchemaIssue.backing(error)
    return json_string_pattern(pattern^, retained^, memory)
