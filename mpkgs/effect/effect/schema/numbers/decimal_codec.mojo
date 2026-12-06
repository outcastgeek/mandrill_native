"""Ordinary decimal-as-string codec using the supplied growing R authority."""
from ..decimal import Decimal, DecimalError
from ..codec import (
    ReusablePureCodec,
    ValidatingCodec,
    WritingCodec,
    JsonWritingCodec,
    UnconfiguredValidatingCodec,
    RawPureCodec,
)
from ..json import JsonValue, ValueKind
from ..kinds import value_kind
from ..document import growing_document
from ..context import ParseContext
from ..issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ..ast import SchemaAst, SchemaShape, PrimitiveShape, HasSchemaAst
from ..owned_writer import JsonWriter
from ..writer import write_string
from ...memory.storage import PreparedMemory, MemoryError
from ...encoding.bytes import PreparedBytes


def decimal_json_issue(var issue: SchemaIssue) -> SchemaIssue:
    if issue.kind != SchemaIssueKind.invalid_decimal:
        return issue^
    var invalid = SchemaIssue(SchemaIssueKind.invalid_value)
    invalid.detail = IssueSegment.field("decimal_syntax")
    return invalid^


def decode_decimal_json(
    value: JsonValue, memory: PreparedMemory
) raises SchemaIssue -> Decimal:
    var kind = value.kind()
    if kind != ValueKind.string:
        raise SchemaIssue(
            SchemaIssueKind.type_mismatch,
            0,
            ValueKind.string,
            value_kind(value),
        )
    var text = value.text()
    try:
        return Decimal.parse(text, memory)
    except error:
        if error.isa[MemoryError]():
            raise SchemaIssue.backing(error[MemoryError])
        raise decimal_json_issue(SchemaIssue(SchemaIssueKind.invalid_decimal))


struct OrdinaryDecimalCodec(
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    ReusablePureCodec,
    UnconfiguredValidatingCodec,
    ValidatingCodec,
    WritingCodec,
):
    comptime A = Decimal
    comptime Encoded = JsonValue
    var _memory: PreparedMemory
    var _ast: SchemaAst

    def __init__(out self, *, var memory: PreparedMemory, var ast: SchemaAst):
        self._memory = memory^
        self._ast = ast^

    def try_clone(self) raises MemoryError -> Self:
        return Self(memory=self._memory.try_clone(), ast=self._ast.try_clone())

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Decimal:
        context.visit()
        return self.decode_unconfigured(value)

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Decimal:
        return decode_decimal_json(value, self._memory)

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Decimal:
        return self.decode_unconfigured(value)

    def encode(
        self, value: Decimal, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self.encode_unconfigured(value)

    def encode_unconfigured(
        self, value: Decimal
    ) raises SchemaIssue -> JsonValue:
        var document = growing_document(self._memory)
        var root = document.make(ValueKind.string, 1, value.as_span())
        return document^.finish(root)

    def encode_callback_ref(
        self, value: Decimal, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        return self.encode_unconfigured(value)

    def validate(
        self, value: Decimal, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()

    def validate_unconfigured(self, value: Decimal) raises SchemaIssue:
        pass

    def validate_callback_ref(
        self, value: Decimal, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self.validate_unconfigured(value)

    def write_into(
        self, value: Decimal, mut writer: JsonWriter
    ) raises SchemaIssue:
        writer.string(value.as_str())

    def write(
        self,
        value: Decimal,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        context.visit()
        var start = len(output)
        try:
            write_string(
                value.as_span(), output, context.policy.limits.bytes, start
            )
        except issue:
            try:
                output.truncate(start)
            except:
                pass
            raise issue^


def json_decimal(
    memory: PreparedMemory,
) raises SchemaIssue -> OrdinaryDecimalCodec:
    var source = SchemaAst.primitive(PrimitiveShape.string, memory)
    var shape = SchemaShape.checked_named(source^, "decimal_syntax", memory)
    var ast = SchemaAst.new(shape^, memory)
    try:
        return OrdinaryDecimalCodec(memory=memory.try_clone(), ast=ast^)
    except error:
        raise SchemaIssue.backing(error)


def json_ordinary_decimal(
    memory: PreparedMemory,
) raises SchemaIssue -> OrdinaryDecimalCodec:
    return json_decimal(memory)
