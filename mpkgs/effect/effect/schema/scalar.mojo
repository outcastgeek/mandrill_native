"""Typed prepared scalar codecs with genuine validators and direct writers."""
from .codec import (
    ReusablePureCodec,
    ValidatingCodec,
    WritingCodec,
    EquivalenceCodec,
    JsonWritingCodec,
    UnconfiguredValidatingCodec,
    RawPureCodec,
)
from .owned_writer import JsonWriter
from std.collections.string import StringSpan
from ..encoding.schema_binary.numeric import format_number, NumberText
from .document import (
    PreparedJsonDocument,
    admit_document,
    admit_document_unconfigured,
    growing_document,
)
from std.builtin.rebind import rebind_var
from .json import (
    JsonValue,
    PreparedJsonString,
    PreparedJsonParserPool,
    ValueKind,
    _equal,
)
from .writer import PreparedJsonWriterPool, write_string, emit
from .context import ParseContext, ParsePolicy
from .issue import SchemaIssue, SchemaIssueKind, SchemaResource, IssueSegment
from .validation import _scalars
from .kinds import value_kind
from .decimal import Decimal, parse_decimal
from .ast import SchemaAst, SchemaShape, PrimitiveShape, HasSchemaAst
from ..encoding.bytes import PreparedBytes, SharedPreparedBytes
from ..memory.storage import MemoryError
from ..memory.storage import PreparedMemory
from .strings import OwnedStringCodec, json_owned_string
from std.math import isfinite
from ..time.duration import UtcMillis


trait _ScalarShape:
    comptime A: Movable & Deinitable
    comptime kind: Int

    @staticmethod
    def read(
        value: JsonValue,
        parser: PreparedJsonParserPool,
        writers: PreparedJsonWriterPool,
    ) raises SchemaIssue -> Self.A:
        ...

    @staticmethod
    def validate(value: Self.A) raises SchemaIssue:
        ...

    @staticmethod
    def write(
        value: Self.A, mut output: PreparedBytes, maximum: Int, start: Int
    ) raises SchemaIssue:
        ...

    @staticmethod
    def retain_encoded(
        value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> Optional[JsonValue]:
        return None


struct ScalarCodec[S: _ScalarShape](
    EquivalenceCodec where S == _Bool or S == _I64 or S == _U64 or S == _String,
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
):
    comptime A = Self.S.A
    comptime Encoded = JsonValue
    var _parser: PreparedJsonParserPool
    var _writers: PreparedJsonWriterPool
    var _ast: SchemaAst

    def __init__(
        out self,
        parser: PreparedJsonParserPool,
        writers: PreparedJsonWriterPool,
    ) raises MemoryError:
        self._parser = parser.try_clone().with_writers(writers.try_clone())
        self._writers = writers.try_clone()
        try:
            self._ast = _ast[Self.S](parser, writers)
        except issue:
            if case .some(ref error) = issue.memory:
                raise error.copy()
            raise MemoryError(MemoryError.InvalidLayout)

    def __init__(
        out self,
        *,
        var parser: PreparedJsonParserPool,
        var writers: PreparedJsonWriterPool,
        var ast: SchemaAst,
    ):
        self._parser = parser^
        self._writers = writers^
        self._ast = ast^

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            parser=self._parser.try_clone(),
            writers=self._writers.try_clone(),
            ast=self._ast.try_clone(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        return Self.S.read(value, self._parser, self._writers)

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        Self.S.validate(value)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        Self.S.validate(value)
        comptime if Self.S == _String:
            try:
                return rebind[PreparedJsonString](value)._value.try_clone()
            except error:
                raise SchemaIssue.backing(error)
        else:
            var document = admit_document_unconfigured(self._parser)
            var root = _make_scalar[Self.S](value, document)
            return document^.finish(root)

    def equivalent(
        self, left: Self.A, right: Self.A
    ) -> Bool where (
        Self.S == _Bool or Self.S == _I64 or Self.S == _U64 or Self.S == _String
    ):
        return _equivalent_scalar[Self.S](left, right)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        _write_scalar_into[Self.S](value, writer)

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self._decode_configured(value, context)

    def _decode_configured(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        _check_scalar_budget[Self.S](value, context)
        return Self.S.read(value, self._parser, self._writers)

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
        _check_typed_budget[Self.S](value, context)
        Self.S.validate(value)
        var retained = Self.S.retain_encoded(value, context)
        if retained:
            return retained.take()
        var document = admit_document(self._parser, context.policy)
        var root = _make_scalar[Self.S](value, document)
        return document^.finish(root)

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
        _check_typed_budget[Self.S](value, context)
        Self.S.validate(value)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            _check_typed_budget[Self.S](value, context.value())
        Self.S.validate(value)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        context.visit()
        _check_typed_budget[Self.S](value, context)
        Self.S.validate(value)
        var start = len(output)
        output.clear_write_error()
        try:
            Self.S.write(value, output, context.policy.limits.bytes, start)
            _check(output)
            if len(output) - start > context.policy.limits.bytes:
                raise SchemaIssue(
                    SchemaIssueKind.byte_limit,
                    0,
                    context.policy.limits.bytes,
                    len(output) - start,
                )
        except issue:
            try:
                output.truncate(start)
            except:
                pass
            output.clear_write_error()
            raise issue^


def _equivalent_scalar[S: _ScalarShape](left: S.A, right: S.A) -> Bool:
    comptime if S == _Null:
        return True
    elif S == _Bool:
        return rebind[Bool](left) == rebind[Bool](right)
    elif S == _I64:
        return rebind[Int64](left) == rebind[Int64](right)
    elif S == _U64:
        return rebind[UInt64](left) == rebind[UInt64](right)
    elif S == _F64:
        return rebind[Float64](left) == rebind[Float64](right)
    elif S == _UtcMillis:
        return rebind[UtcMillis](left) == rebind[UtcMillis](right)
    elif S == _Decimal:
        return rebind[Decimal](left).equals(rebind[Decimal](right))
    else:
        try:
            return _equal(
                rebind[PreparedJsonString](left).as_span(),
                rebind[PreparedJsonString](right).as_span(),
            )
        except:
            return False


def _write_scalar_into[
    S: _ScalarShape
](value: S.A, mut writer: JsonWriter) raises SchemaIssue:
    S.validate(value)
    comptime if S == _Null:
        writer.null()
    elif S == _Bool:
        writer.boolean(rebind[Bool](value))
    elif S == _I64:
        writer.i64(rebind[Int64](value))
    elif S == _U64:
        writer.u64(rebind[UInt64](value))
    elif S == _F64:
        var text = format_number(rebind[Float64](value))
        writer.number(StringSpan(unsafe_from_utf8=text.as_slice()))
    elif S == _UtcMillis:
        writer.i64(rebind[UtcMillis](value).value())
    elif S == _Decimal:
        writer.string(
            StringSpan(unsafe_from_utf8=rebind[Decimal](value).as_span())
        )
    else:
        writer.string(
            StringSpan(
                unsafe_from_utf8=rebind[PreparedJsonString](value).as_span()
            )
        )


def _check(output: PreparedBytes) raises SchemaIssue:
    try:
        output.check_write()
    except error:
        raise SchemaIssue.backing(error)


def _make_scalar[
    S: _ScalarShape
](value: S.A, mut document: PreparedJsonDocument) raises SchemaIssue -> Int:
    comptime if S == _Null:
        return document.make(
            ValueKind.null, 1, Span[mut=False, UInt8, ImmStaticOrigin]()
        )
    elif S == _Bool:
        return document.make(
            ValueKind.boolean,
            1,
            Span[mut=False, UInt8, ImmStaticOrigin](),
            rebind[Bool](value),
        )
    elif S == _String:
        return document.make(
            ValueKind.string, 1, rebind[PreparedJsonString](value).as_span()
        )
    elif S == _Decimal:
        return document.make(
            ValueKind.string, 1, rebind[Decimal](value).as_span()
        )
    elif S == _F64:
        var text = format_number(rebind[Float64](value))
        return document.make(ValueKind.number, 1, text.as_slice())
    else:
        var text = NumberText()
        comptime if S == _I64:
            rebind[Int64](value).write_to(text)
        elif S == _U64:
            rebind[UInt64](value).write_to(text)
        elif S == _UtcMillis:
            rebind[UtcMillis](value).value().write_to(text)
        return document.make(ValueKind.number, 1, text.as_slice())


def _check_scalar_budget[
    S: _ScalarShape
](value: JsonValue, context: ParseContext) raises SchemaIssue:
    if not context._schema_policy:
        return
    ref policy = context._schema_policy.value()
    comptime if S == _I64 or S == _U64:
        if value.kind() == ValueKind.number:
            var digits = 0
            for byte in value.text():
                if byte >= UInt8(48) and byte <= UInt8(57):
                    digits += 1
            if digits > policy.integer_digits:
                var issue = SchemaIssue(
                    SchemaIssueKind.resource_demand,
                    0,
                    policy.integer_digits,
                    digits,
                )
                issue.resource = SchemaResource.IntegerDigits
                raise issue^
    elif S == _String:
        if value.kind() == ValueKind.string:
            _string_budget(value.text(), policy.string_length)


def _string_budget(
    value: Span[mut=False, UInt8, _], maximum: Int
) raises SchemaIssue:
    _scalars(value, maximum)


def _check_typed_budget[
    S: _ScalarShape
](value: S.A, context: ParseContext) raises SchemaIssue:
    comptime if S == _String:
        if context._schema_policy:
            _string_budget(
                rebind[PreparedJsonString](value).as_span(),
                context._schema_policy.value().string_length,
            )
    elif S == _I64 or S == _U64:
        if context._schema_policy:
            var magnitude: UInt64
            comptime if S == _I64:
                var signed = Int128(rebind[Int64](value))
                magnitude = UInt64(-signed if signed < 0 else signed)
            else:
                magnitude = rebind[UInt64](value)
            var digits = 1
            while magnitude >= 10:
                magnitude //= 10
                digits += 1
            var maximum = context._schema_policy.value().integer_digits
            if digits > maximum:
                var issue = SchemaIssue(
                    SchemaIssueKind.resource_demand, 0, maximum, digits
                )
                issue.resource = SchemaResource.IntegerDigits
                raise issue^


def _literal(
    text: StaticString, mut output: PreparedBytes, maximum: Int, start: Int
) raises SchemaIssue:
    for byte in text.as_bytes():
        if len(output) - start >= maximum:
            raise SchemaIssue(
                SchemaIssueKind.byte_limit, 0, maximum, len(output) - start + 1
            )
        emit(output, byte)


struct _Null(_ScalarShape):
    comptime A = NoneType
    comptime kind = ValueKind.null

    @staticmethod
    def read(
        value: JsonValue,
        parser: PreparedJsonParserPool,
        writers: PreparedJsonWriterPool,
    ) raises SchemaIssue -> NoneType:
        if value.kind() != ValueKind.null:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.null,
                value_kind(value),
            )
        return None

    @staticmethod
    def validate(value: NoneType) raises SchemaIssue:
        pass

    @staticmethod
    def write(
        value: NoneType, mut output: PreparedBytes, maximum: Int, start: Int
    ) raises SchemaIssue:
        _literal("null", output, maximum, start)


struct _Bool(_ScalarShape):
    comptime A = Bool
    comptime kind = ValueKind.boolean

    @staticmethod
    def read(
        value: JsonValue,
        parser: PreparedJsonParserPool,
        writers: PreparedJsonWriterPool,
    ) raises SchemaIssue -> Bool:
        if value.kind() != ValueKind.boolean:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.boolean,
                value_kind(value),
            )
        return value.as_bool()

    @staticmethod
    def validate(value: Bool) raises SchemaIssue:
        pass

    @staticmethod
    def write(
        value: Bool, mut output: PreparedBytes, maximum: Int, start: Int
    ) raises SchemaIssue:
        if value:
            _literal("true", output, maximum, start)
        else:
            _literal("false", output, maximum, start)


struct _I64(_ScalarShape):
    comptime A = Int64
    comptime kind = ValueKind.number

    @staticmethod
    def read(
        value: JsonValue,
        parser: PreparedJsonParserPool,
        writers: PreparedJsonWriterPool,
    ) raises SchemaIssue -> Int64:
        if value.kind() != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.integer,
                value_kind(value),
            )
        return value.as_i64()

    @staticmethod
    def validate(value: Int64) raises SchemaIssue:
        pass

    @staticmethod
    def write(
        value: Int64, mut output: PreparedBytes, maximum: Int, start: Int
    ) raises SchemaIssue:
        value.write_to(output)


struct _U64(_ScalarShape):
    comptime A = UInt64
    comptime kind = ValueKind.number

    @staticmethod
    def read(
        value: JsonValue,
        parser: PreparedJsonParserPool,
        writers: PreparedJsonWriterPool,
    ) raises SchemaIssue -> UInt64:
        if value.kind() != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.integer,
                value_kind(value),
            )
        return value.as_u64()

    @staticmethod
    def validate(value: UInt64) raises SchemaIssue:
        pass

    @staticmethod
    def write(
        value: UInt64, mut output: PreparedBytes, maximum: Int, start: Int
    ) raises SchemaIssue:
        value.write_to(output)


struct _F64(_ScalarShape):
    comptime A = Float64
    comptime kind = ValueKind.number

    @staticmethod
    def read(
        value: JsonValue,
        parser: PreparedJsonParserPool,
        writers: PreparedJsonWriterPool,
    ) raises SchemaIssue -> Float64:
        return value.as_f64()

    @staticmethod
    def validate(value: Float64) raises SchemaIssue:
        if not isfinite(value):
            raise SchemaIssue(SchemaIssueKind.non_finite)

    @staticmethod
    def write(
        value: Float64, mut output: PreparedBytes, maximum: Int, start: Int
    ) raises SchemaIssue:
        value.write_to(output)


struct _String(_ScalarShape):
    comptime A = PreparedJsonString
    comptime kind = ValueKind.string

    @staticmethod
    def read(
        value: JsonValue,
        parser: PreparedJsonParserPool,
        writers: PreparedJsonWriterPool,
    ) raises SchemaIssue -> PreparedJsonString:
        if value.kind() != ValueKind.string:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.string,
                value_kind(value),
            )
        return value.as_string()

    @staticmethod
    def validate(value: PreparedJsonString) raises SchemaIssue:
        _ = value.as_span()

    @staticmethod
    def write(
        value: PreparedJsonString,
        mut output: PreparedBytes,
        maximum: Int,
        start: Int,
    ) raises SchemaIssue:
        write_string(value.as_span(), output, maximum, start)

    @staticmethod
    def retain_encoded(
        value: PreparedJsonString, mut context: ParseContext
    ) raises SchemaIssue -> Optional[JsonValue]:
        _ = value.as_span()
        try:
            return value._value.try_clone()
        except error:
            raise SchemaIssue.backing(error)


struct _Decimal(_ScalarShape):
    comptime A = Decimal
    comptime kind = ValueKind.string

    @staticmethod
    def read(
        value: JsonValue,
        parser: PreparedJsonParserPool,
        writers: PreparedJsonWriterPool,
    ) raises SchemaIssue -> Decimal:
        if value.kind() != ValueKind.string:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.string,
                value_kind(value),
            )
        var text = value.text()
        try:
            return Decimal.parse(text, parser._controls)
        except error:
            if error.isa[MemoryError]():
                raise SchemaIssue.backing(error[MemoryError])
            var issue = SchemaIssue(SchemaIssueKind.invalid_value)
            issue.detail = IssueSegment.field("decimal_syntax")
            raise issue^

    @staticmethod
    def validate(value: Decimal) raises SchemaIssue:
        pass

    @staticmethod
    def write(
        value: Decimal, mut output: PreparedBytes, maximum: Int, start: Int
    ) raises SchemaIssue:
        write_string(value.as_span(), output, maximum, start)


struct _UtcMillis(_ScalarShape):
    comptime A = UtcMillis
    comptime kind = ValueKind.number

    @staticmethod
    def read(
        value: JsonValue,
        parser: PreparedJsonParserPool,
        writers: PreparedJsonWriterPool,
    ) raises SchemaIssue -> UtcMillis:
        if value.kind() != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.integer,
                value_kind(value),
            )
        return UtcMillis(value.as_i64())

    @staticmethod
    def validate(value: UtcMillis) raises SchemaIssue:
        pass

    @staticmethod
    def write(
        value: UtcMillis, mut output: PreparedBytes, maximum: Int, start: Int
    ) raises SchemaIssue:
        value.value().write_to(output)


def json_utc_millis(
    parser: PreparedJsonParserPool, writers: PreparedJsonWriterPool
) raises MemoryError -> ScalarCodec[_UtcMillis]:
    return ScalarCodec[_UtcMillis](parser, writers)


def json_null(
    parser: PreparedJsonParserPool, writers: PreparedJsonWriterPool
) raises MemoryError -> ScalarCodec[_Null]:
    return ScalarCodec[_Null](parser, writers)


def json_bool(
    parser: PreparedJsonParserPool, writers: PreparedJsonWriterPool
) raises MemoryError -> ScalarCodec[_Bool]:
    return ScalarCodec[_Bool](parser, writers)


def json_i64(
    parser: PreparedJsonParserPool, writers: PreparedJsonWriterPool
) raises MemoryError -> ScalarCodec[_I64]:
    return ScalarCodec[_I64](parser, writers)


def json_u64(
    parser: PreparedJsonParserPool, writers: PreparedJsonWriterPool
) raises MemoryError -> ScalarCodec[_U64]:
    return ScalarCodec[_U64](parser, writers)


def json_f64(
    parser: PreparedJsonParserPool, writers: PreparedJsonWriterPool
) raises MemoryError -> ScalarCodec[_F64]:
    return ScalarCodec[_F64](parser, writers)


def json_string(
    parser: PreparedJsonParserPool, writers: PreparedJsonWriterPool
) raises MemoryError -> ScalarCodec[_String]:
    return ScalarCodec[_String](parser, writers)


def json_string(
    memory: PreparedMemory,
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
) raises SchemaIssue -> OwnedStringCodec:
    return json_owned_string(memory, parser, writers)


def json_string(memory: PreparedMemory) raises SchemaIssue -> OwnedStringCodec:
    return json_owned_string(memory)


def json_decimal(
    parser: PreparedJsonParserPool, writers: PreparedJsonWriterPool
) raises MemoryError -> ScalarCodec[_Decimal]:
    return ScalarCodec[_Decimal](parser, writers)


def _ast[
    S: _ScalarShape
](
    parser: PreparedJsonParserPool, writers: PreparedJsonWriterPool
) raises SchemaIssue -> SchemaAst:
    return _scalar_ast[S](parser._controls)


def _scalar_ast[
    S: _ScalarShape
](memory: PreparedMemory) raises SchemaIssue -> SchemaAst:
    var kind = PrimitiveShape.any
    comptime if S == _Null:
        kind = PrimitiveShape.null
    elif S == _Bool:
        kind = PrimitiveShape.boolean
    elif S == _I64 or S == _U64 or S == _UtcMillis:
        kind = PrimitiveShape.integer
    elif S == _F64:
        kind = PrimitiveShape.number
    elif S == _String or S == _Decimal:
        kind = PrimitiveShape.string
    else:
        return SchemaAst.new(SchemaShape.opaque(), memory)
    var ast = SchemaAst.primitive(kind, memory)
    comptime if S == _I64 or S == _UtcMillis:
        return SchemaAst.new(
            SchemaShape.integer_range(ast^, Int64.min, Int64.max, memory),
            memory,
        )
    elif S == _U64:
        return SchemaAst.new(
            SchemaShape.unsigned_range(ast^, UInt64.min, UInt64.max, memory),
            memory,
        )
    comptime if S == _Decimal:
        return SchemaAst.new(
            SchemaShape.checked_named(ast^, "decimal_syntax", memory), memory
        )
    return ast^


@fieldwise_init
struct OrdinaryScalarCodec[S: _ScalarShape](
    EquivalenceCodec where S == _Bool or S == _I64 or S == _U64,
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
):
    comptime A = Self.S.A
    comptime Encoded = JsonValue
    var memory: PreparedMemory
    var metadata: SchemaAst

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.memory.try_clone(), self.metadata.try_clone())

    def ast(ref self) -> ref[self] SchemaAst:
        return self.metadata

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        from .prepared_scalar import _read

        comptime if Self.S == _UtcMillis:
            if value.kind() != ValueKind.number:
                raise SchemaIssue(
                    SchemaIssueKind.type_mismatch,
                    0,
                    ValueKind.integer,
                    value_kind(value),
                )
            return rebind_var[Self.A](UtcMillis(value.as_i64()))
        else:
            return _read[Self.S](value)

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self._decode_configured(value, context)

    def _decode_configured(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        _check_scalar_budget[Self.S](value, context)
        return self.decode_unconfigured(value)

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        if context:
            return self._decode_configured(value, context.value())
        return self.decode_unconfigured(value)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        Self.S.validate(value)
        var document = growing_document(self.memory)
        var root = _make_scalar[Self.S](value, document)
        return document^.finish(root)

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self._encode_configured(value, context)

    def _encode_configured(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        _check_typed_budget[Self.S](value, context)
        return self.encode_unconfigured(value)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        if context:
            return self._encode_configured(value, context.value())
        return self.encode_unconfigured(value)

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        Self.S.validate(value)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            _check_typed_budget[Self.S](value, context.value())
        Self.S.validate(value)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        _check_typed_budget[Self.S](value, context)
        Self.S.validate(value)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        _write_scalar_into[Self.S](value, writer)

    def equivalent(
        self, left: Self.A, right: Self.A
    ) -> Bool where Self.S == _Bool or Self.S == _I64 or Self.S == _U64:
        return _equivalent_scalar[Self.S](left, right)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        self.validate(value, context)
        var start = len(output)
        output.clear_write_error()
        try:
            Self.S.write(value, output, context.policy.limits.bytes, start)
            _check(output)
            if len(output) - start > context.policy.limits.bytes:
                raise SchemaIssue.limit(SchemaResource.Bytes)
        except issue:
            try:
                output.truncate(start)
            except:
                pass
            output.clear_write_error()
            raise issue^


def _ordinary_scalar[
    S: _ScalarShape
](memory: PreparedMemory) raises SchemaIssue -> OrdinaryScalarCodec[S]:
    var ast = _scalar_ast[S](memory)
    try:
        return OrdinaryScalarCodec[S](memory.try_clone(), ast^)
    except error:
        raise SchemaIssue.backing(error)


def json_null(
    memory: PreparedMemory,
) raises SchemaIssue -> OrdinaryScalarCodec[_Null]:
    return _ordinary_scalar[_Null](memory)


def json_bool(
    memory: PreparedMemory,
) raises SchemaIssue -> OrdinaryScalarCodec[_Bool]:
    return _ordinary_scalar[_Bool](memory)


def json_i64(
    memory: PreparedMemory,
) raises SchemaIssue -> OrdinaryScalarCodec[_I64]:
    return _ordinary_scalar[_I64](memory)


def json_u64(
    memory: PreparedMemory,
) raises SchemaIssue -> OrdinaryScalarCodec[_U64]:
    return _ordinary_scalar[_U64](memory)


def json_f64(
    memory: PreparedMemory,
) raises SchemaIssue -> OrdinaryScalarCodec[_F64]:
    return _ordinary_scalar[_F64](memory)


def json_utc_millis(
    memory: PreparedMemory,
) raises SchemaIssue -> OrdinaryScalarCodec[_UtcMillis]:
    return _ordinary_scalar[_UtcMillis](memory)


from .numbers.decimal_codec import OrdinaryDecimalCodec, json_ordinary_decimal


def json_decimal(
    memory: PreparedMemory,
) raises SchemaIssue -> OrdinaryDecimalCodec:
    return json_ordinary_decimal(memory)
