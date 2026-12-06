"""Unicode string constraints with a checked matcher capability and exact diagnostics."""
from ..codec import (
    ReusablePureCodec,
    ValidatingCodec,
    WritingCodec,
    EquivalenceCodec,
    JsonWritingCodec,
    UnconfiguredValidatingCodec,
    RawPureCodec,
)
from ..validation import _scalars
from ..scalar import ScalarCodec, _String, json_string
from ..json import JsonValue, PreparedJsonString, PreparedJsonParserPool, _equal
from ..writer import PreparedJsonWriterPool
from ..owned_writer import JsonWriter
from ..ast import (
    SchemaAst,
    SchemaShape,
    PrimitiveShape,
    HasSchemaAst,
    StringLengthUnit,
)
from ..context import ParseContext
from ..issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ...encoding.bytes import PreparedBytes, SharedPreparedBytes
from ...memory.storage import MemoryError
from std.collections.string import StringSpan


trait CheckedStringPattern(Deinitable, Movable):
    def try_clone(self) raises MemoryError -> Self:
        ...

    def matches(
        self, text: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Bool:
        ...

    def matches_in(
        self, text: Span[mut=False, UInt8, _], mut context: ParseContext
    ) raises SchemaIssue -> Bool:
        ...

    def has_prepared_cache(self) -> Bool:
        ...


struct NoStringPattern(CheckedStringPattern):
    def __init__(out self):
        pass

    def try_clone(self) raises MemoryError -> Self:
        return Self()

    def matches(
        self, text: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Bool:
        return True

    def matches_in(
        self, text: Span[mut=False, UInt8, _], mut context: ParseContext
    ) raises SchemaIssue -> Bool:
        return True

    def has_prepared_cache(self) -> Bool:
        return True


@fieldwise_init
struct StringConstraints[P: CheckedStringPattern = NoStringPattern](Movable):
    var minimum: Int
    var maximum: Int
    var pattern: Optional[Self.P]
    var uuid_v4: Bool

    def try_clone(self) raises MemoryError -> Self:
        var pattern: Optional[Self.P] = None
        if self.pattern:
            pattern = self.pattern.value().try_clone()
        return Self(self.minimum, self.maximum, pattern^, self.uuid_v4)


def _constraint(name: StaticString, operand: IssueSegment) raises SchemaIssue:
    var issue = SchemaIssue(SchemaIssueKind.constraint)
    issue.detail = IssueSegment.field(name)
    try:
        issue.operand = operand.try_clone()
    except error:
        raise SchemaIssue.backing(error)
    raise issue^


def _hex(byte: UInt8) -> Bool:
    return (
        (byte >= 48 and byte <= 57)
        or (byte >= 65 and byte <= 70)
        or (byte >= 97 and byte <= 102)
    )


def _uuid(text: Span[mut=False, UInt8, _]) -> Bool:
    if len(text) != 36:
        return False
    for index in range(36):
        var byte = text[index]
        if index == 8 or index == 13 or index == 18 or index == 23:
            if byte != 45:
                return False
        elif index == 14:
            if byte != 52:
                return False
        elif index == 19:
            if (
                byte != 56
                and byte != 57
                and byte != 97
                and byte != 98
                and byte != 65
                and byte != 66
            ):
                return False
        elif not _hex(byte):
            return False
    return True


def _length(
    minimum: Int,
    maximum: Int,
    operand: IssueSegment,
    text: Span[mut=False, UInt8, _],
) raises SchemaIssue:
    var count = 0
    for byte in text:
        if (byte & UInt8(192)) != UInt8(128):
            count += 1
    if count < minimum or count > maximum:
        _constraint("stringLength", operand)


def _uuid_constraint(
    required: Bool, text: Span[mut=False, UInt8, _]
) raises SchemaIssue:
    if required and not _uuid(text):
        _constraint("uuid", IssueSegment.field("v4"))


@fieldwise_init
struct StringConstraintsCodec[P: CheckedStringPattern](
    EquivalenceCodec,
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
):
    comptime A = PreparedJsonString
    comptime Encoded = JsonValue
    var source: ScalarCodec[_String]
    var constraints: StringConstraints[Self.P]
    var length_operand: IssueSegment
    var _ast: SchemaAst

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.source.try_clone(),
            self.constraints.try_clone(),
            self.length_operand.try_clone(),
            self._ast.try_clone(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def equivalent(self, left: Self.A, right: Self.A) -> Bool:
        return self.source.equivalent(left, right)

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        var text = value.as_span()
        self._content(text)
        if (
            self.constraints.pattern
            and not self.constraints.pattern.value().matches(text)
        ):
            raise SchemaIssue(SchemaIssueKind.pattern)
        self._uuid(text)

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        var decoded = self.source.decode_unconfigured(value)
        self.validate_unconfigured(decoded)
        return decoded^

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        self.validate_unconfigured(value)
        return self.source.encode_unconfigured(value)

    def _content(self, text: Span[mut=False, UInt8, _]) raises SchemaIssue:
        _length(
            self.constraints.minimum,
            self.constraints.maximum,
            self.length_operand,
            text,
        )

    def _uuid(self, text: Span[mut=False, UInt8, _]) raises SchemaIssue:
        _uuid_constraint(self.constraints.uuid_v4, text)

    def _validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        self._checks(value, context)

    def _checks(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        var text = value.as_span()
        if context._schema_policy:
            _scalars(text, context._schema_policy.value().string_length)
        self._content(text)
        if (
            self.constraints.pattern
            and not self.constraints.pattern.value().matches_in(text, context)
        ):
            raise SchemaIssue(SchemaIssueKind.pattern)
        self._uuid(text)

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self._decode_configured(value, context)

    def _decode_configured(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        var child = context.descend()
        var decoded = self.source.decode(value, child)
        self._content(decoded.as_span())
        if (
            self.constraints.pattern
            and not self.constraints.pattern.value().matches_in(
                decoded.as_span(), context
            )
        ):
            raise SchemaIssue(SchemaIssueKind.pattern)
        self._uuid(decoded.as_span())
        return decoded^

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        if context:
            return self._decode_configured(value, context.value())
        return self.decode_unconfigured(value)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        self._validate(value, context)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            self._checks(value, context.value())
        else:
            self.validate_unconfigured(value)

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self._encode_configured(value, context)

    def _encode_configured(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        self._checks(value, context)
        try:
            return value._value.try_clone()
        except error:
            raise SchemaIssue.backing(error)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        if context:
            return self._encode_configured(value, context.value())
        return self.encode_unconfigured(value)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        self._validate(value, context)
        self.source.write(value, output, context)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        var text = value.as_span()
        self._content(text)
        if (
            self.constraints.pattern
            and not self.constraints.pattern.value().matches(text)
        ):
            raise SchemaIssue(SchemaIssueKind.pattern)
        self._uuid(text)
        writer.string(StringSpan(unsafe_from_utf8=text))


def json_string_constraints[
    P: CheckedStringPattern
](
    var constraints: StringConstraints[P],
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
) raises SchemaIssue -> StringConstraintsCodec[P]:
    if constraints.minimum < 0 or constraints.maximum < constraints.minimum:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var text = writers.checkout()
    var operand: SharedPreparedBytes
    try:
        constraints.minimum.write_to(text)
        text.extend("..=".as_bytes())
        constraints.maximum.write_to(text)
        text.check_write()
        operand = text^.share(parser._controls)
    except error:
        raise SchemaIssue.backing(error)
    var name = IssueSegment.prepared_field(operand^)
    var primitive = SchemaAst.primitive(PrimitiveShape.string, parser._controls)
    var ast = SchemaAst.new(
        SchemaShape.string_length(
            primitive^,
            constraints.minimum,
            constraints.maximum,
            StringLengthUnit.unicode_scalars,
            parser._controls,
        ),
        parser._controls,
    )
    if constraints.pattern or constraints.uuid_v4:
        var checked = writers.checkout()
        var shared: SharedPreparedBytes
        try:
            checked.extend("checked_string".as_bytes())
            shared = checked^.share(parser._controls)
        except error:
            raise SchemaIssue.backing(error)
        ast = SchemaAst.new(
            SchemaShape.checked(ast^, shared^, parser._controls),
            parser._controls,
        )
    var source: ScalarCodec[_String]
    try:
        source = json_string(parser, writers)
    except error:
        raise SchemaIssue.backing(error)
    return StringConstraintsCodec[P](source^, constraints^, name^, ast^)


def json_prepared_string_constraints[
    P: CheckedStringPattern
](
    var constraints: StringConstraints[P],
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
) raises SchemaIssue -> StringConstraintsCodec[P]:
    if (
        constraints.pattern
        and not constraints.pattern.value().has_prepared_cache()
    ):
        raise SchemaIssue.backing(
            MemoryError(MemoryError.UnsupportedRunContract)
        )
    return json_string_constraints(constraints^, parser, writers)


from ..strings import SchemaString, OwnedStringCodec, json_owned_string
from ...memory.storage import PreparedMemory


@fieldwise_init
struct OwnedStringConstraintsCodec[P: CheckedStringPattern](
    EquivalenceCodec,
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
):
    comptime A = SchemaString
    comptime Encoded = JsonValue
    var source: OwnedStringCodec
    var constraints: StringConstraints[Self.P]
    var length_operand: IssueSegment
    var _ast: SchemaAst

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.source.try_clone(),
            self.constraints.try_clone(),
            self.length_operand.try_clone(),
            self._ast.try_clone(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def _standalone(self, value: Self.A) raises SchemaIssue:
        var text = value.as_span()
        _length(
            self.constraints.minimum,
            self.constraints.maximum,
            self.length_operand,
            text,
        )
        if (
            self.constraints.pattern
            and not self.constraints.pattern.value().matches(text)
        ):
            raise SchemaIssue(SchemaIssueKind.pattern)
        _uuid_constraint(self.constraints.uuid_v4, text)

    def _configured(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        var text = value.as_span()
        if context._schema_policy:
            _scalars(text, context._schema_policy.value().string_length)
        _length(
            self.constraints.minimum,
            self.constraints.maximum,
            self.length_operand,
            text,
        )
        if (
            self.constraints.pattern
            and not self.constraints.pattern.value().matches_in(text, context)
        ):
            raise SchemaIssue(SchemaIssueKind.pattern)
        _uuid_constraint(self.constraints.uuid_v4, text)

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        var decoded = self.source.decode_unconfigured(value)
        self._standalone(decoded)
        return decoded^

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        self._standalone(value)
        return self.source.encode_unconfigured(value)

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        self._standalone(value)

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self._decode_configured(value, context)

    def _decode_configured(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        var child = context.descend()
        var decoded = self.source.decode(value, child)
        self._configured(decoded, context)
        return decoded^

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
        self._configured(value, context)
        return self.source.encode_unconfigured(value)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        if context:
            return self._encode_configured(value, context.value())
        return self.encode_unconfigured(value)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        self._configured(value, context)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            self._configured(value, context.value())
        else:
            self.validate_unconfigured(value)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        self._configured(value, context)
        self.source.write(value, output, context)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        self._standalone(value)
        self.source.write_into(value, writer)

    def equivalent(self, left: Self.A, right: Self.A) -> Bool:
        return self.source.equivalent(left, right)


def json_string_constraints[
    P: CheckedStringPattern
](
    var constraints: StringConstraints[P],
    memory: PreparedMemory,
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
) raises SchemaIssue -> OwnedStringConstraintsCodec[P]:
    return json_string_constraints(constraints^, memory)


def json_string_constraints[
    P: CheckedStringPattern
](
    var constraints: StringConstraints[P], memory: PreparedMemory
) raises SchemaIssue -> OwnedStringConstraintsCodec[P]:
    from ...encoding.owned import EncodingBytes

    if constraints.minimum < 0 or constraints.maximum < constraints.minimum:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var operand: IssueSegment
    try:
        var text = EncodingBytes(memory)
        constraints.minimum.write_to(text)
        text.extend("..=".as_bytes())
        constraints.maximum.write_to(text)
        text.check_write()
        operand = IssueSegment.owned_field(text.as_slice(), memory)
    except error:
        raise SchemaIssue.backing(error)
    var primitive = SchemaAst.primitive(PrimitiveShape.string, memory)
    var ast = SchemaAst.new(
        SchemaShape.string_length(
            primitive^,
            constraints.minimum,
            constraints.maximum,
            StringLengthUnit.unicode_scalars,
            memory,
        ),
        memory,
    )
    if constraints.pattern or constraints.uuid_v4:
        ast = SchemaAst.new(
            SchemaShape.checked_named(ast^, "checked_string", memory), memory
        )
    var source = json_owned_string(memory)
    return OwnedStringConstraintsCodec[P](source^, constraints^, operand^, ast^)
