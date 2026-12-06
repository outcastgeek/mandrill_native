"""Exact ordinary and document-retaining numeric codecs with independent roles."""
from .exact import (
    JsonExactNumber,
    NumericConstraint,
    count_digits,
    _ExactValue,
    NumericEncoding,
)
from .managed import ManagedNumber
from .scratch import (
    PreparedNumericScratchPool,
    OrdinaryNumericScratch,
    NumericScratchSource,
)
from ..codec import (
    ReusablePureCodec,
    ValidatingCodec,
    WritingCodec,
    EquivalenceCodec,
    JsonWritingCodec,
    UnconfiguredValidatingCodec,
    RawPureCodec,
)
from ..json import JsonValue, ValueKind, PreparedJsonParserPool
from ..context import ParseContext
from ..writer import PreparedJsonWriterPool, emit
from ..owned_writer import JsonWriter
from ..ast import SchemaAst, SchemaShape, PrimitiveShape, HasSchemaAst
from ..issue import SchemaIssue, SchemaIssueKind
from ...encoding.bytes import (
    PreparedBytePool,
    PreparedBytes,
    SharedPreparedBytes,
)
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError
from ...memory.buffer import PreparedValues
from std.collections.string import StringSpan


@fieldwise_init
struct PreparedJsonExactNumber(_ExactValue):
    var _owner: JsonValue

    @staticmethod
    def from_encoded(
        value: JsonValue, maximum: Int, encoding: NumericEncoding
    ) raises SchemaIssue -> Self:
        var kind = value.kind()
        if kind != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.number, kind
            )
        var token = value.text()
        if not ManagedNumber.parse(token):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        count_digits(token, maximum)
        try:
            return Self(value.try_clone())
        except error:
            raise SchemaIssue.backing(error)

    def encode_numeric(
        self, encoding: NumericEncoding, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        try:
            return self._owner.try_clone()
        except error:
            raise SchemaIssue.backing(error)

    def encode_unconfigured_numeric(
        self, encoding: NumericEncoding
    ) raises SchemaIssue -> JsonValue:
        try:
            return self._owner.try_clone()
        except error:
            raise SchemaIssue.backing(error)

    def write_numeric(self, mut writer: JsonWriter) raises SchemaIssue:
        writer.tree(self._owner)

    def as_span(
        ref self,
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        var span = self._owner.text()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(span.unsafe_ptr())
            ),
            length=len(span),
        )

    def raw_token(
        self,
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        return self.as_span()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def compare(self, other: Self) raises MemoryError -> Int:
        var token: Span[mut=False, UInt8, origin_of(self)]
        var other_token: Span[mut=False, UInt8, origin_of(other)]
        try:
            token = self.as_span()
            other_token = other.as_span()
        except:
            raise MemoryError(MemoryError.InvalidRange)
        var a = ManagedNumber.parse(token)
        var b = ManagedNumber.parse(other_token)
        if not a or not b:
            raise MemoryError(MemoryError.InvalidRange)
        return a.value().compare(b.value())


struct ExactNumberCodec[
    V: _ExactValue, S: NumericScratchSource = PreparedNumericScratchPool
](
    EquivalenceCodec,
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    ReusablePureCodec,
    UnconfiguredValidatingCodec,
    ValidatingCodec,
    WritingCodec,
):
    comptime A = Self.V
    comptime Encoded = JsonValue
    var _constraints: SharedSlot[PreparedValues[NumericConstraint]]
    var _scratch: Self.S
    var _encoding: NumericEncoding
    var _limit: Int
    var _ast: SchemaAst

    def __init__(
        out self,
        var constraints: SharedSlot[PreparedValues[NumericConstraint]],
        var scratch: Self.S,
        var encoding: NumericEncoding,
        limit: Int,
        var ast: SchemaAst,
    ):
        comptime assert (
            Self.V == JsonExactNumber or Self.V == PreparedJsonExactNumber
        ), "exact numeric value role required"
        self._constraints = constraints^
        self._scratch = scratch^
        self._encoding = encoding^
        self._limit = limit
        self._ast = ast^

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._constraints.try_clone(),
            self._scratch.try_clone(),
            self._encoding.try_clone(),
            self._limit,
            self._ast.try_clone(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def _maximum(self, context: ParseContext) -> Int:
        if context._schema_policy:
            return context._schema_policy.value().integer_digits
        return self._limit

    def _check(self, token: Span[mut=False, UInt8, _]) raises SchemaIssue:
        var predicates = self._constraints.value().as_span()
        for index in range(len(predicates)):
            predicates[index].check_token(token, self._scratch)

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.V:
        context.visit()
        return self._decode(value, self._maximum(context))

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.V:
        return self._decode(value, self._limit)

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.V:
        if context:
            return self._decode(value, self._maximum(context.value()))
        return self.decode_unconfigured(value)

    def _decode(
        self, value: JsonValue, maximum: Int
    ) raises SchemaIssue -> Self.V:
        var kind = value.kind()
        if kind != ValueKind.number:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.number, kind
            )
        var token = value.text()
        count_digits(token, maximum)
        comptime if Self.V == PreparedJsonExactNumber:
            self._check(token)
        var result = Self.V.from_encoded(value, maximum, self._encoding)
        comptime if Self.V == JsonExactNumber:
            self._check(result.as_span())
        return result^

    def encode(
        self, value: Self.V, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self._encode(value, self._maximum(context))

    def encode_callback_ref(
        self, value: Self.V, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        if context:
            return self._encode(value, self._maximum(context.value()))
        return self.encode_unconfigured(value)

    def _encode(
        self, value: Self.V, maximum: Int
    ) raises SchemaIssue -> JsonValue:
        var token = value.as_span()
        self._check(token)
        count_digits(token, maximum)
        return value.encode_unconfigured_numeric(self._encoding)

    def validate(
        self, value: Self.V, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        self._validate(value, self._maximum(context))

    def validate_callback_ref(
        self, value: Self.V, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            self._validate(value, self._maximum(context.value()))
        else:
            self.validate_unconfigured(value)

    def _validate(self, value: Self.V, maximum: Int) raises SchemaIssue:
        var token = value.as_span()
        count_digits(token, maximum)
        self._check(token)

    def encode_unconfigured(
        self, value: Self.V
    ) raises SchemaIssue -> JsonValue:
        return self._encode(value, self._limit)

    def validate_unconfigured(self, value: Self.V) raises SchemaIssue:
        self._validate(value, self._limit)

    def equivalent(self, left: Self.V, right: Self.V) -> Bool:
        try:
            return left.compare(right) == 0
        except:
            return False

    def write(
        self,
        value: Self.V,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        context.visit()
        var token = value.as_span()
        count_digits(token, self._maximum(context))
        self._check(token)
        var parsed = ManagedNumber.parse(token)
        if not parsed:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var length: Int
        try:
            length = parsed.value().normalized_length()
        except error:
            raise SchemaIssue.backing(error)
        var start = len(output)
        try:
            for index in range(length):
                if len(output) - start >= context.policy.limits.bytes:
                    raise SchemaIssue(
                        SchemaIssueKind.byte_limit,
                        0,
                        context.policy.limits.bytes,
                        len(output) - start + 1,
                    )
                emit(output, parsed.value().normalized_byte(index))
        except issue:
            try:
                output.truncate(start)
            except:
                pass
            raise issue^

    def write_into(
        self, value: Self.V, mut writer: JsonWriter
    ) raises SchemaIssue:
        var token = value.as_span()
        count_digits(token, self._limit)
        self._check(token)
        value.write_numeric(writer)


def _make[
    V: _ExactValue, S: NumericScratchSource
](
    var constraints: PreparedValues[NumericConstraint],
    digits_limit: Int,
    scratch: S,
    output: PreparedBytePool,
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    controls: PreparedMemory,
) raises SchemaIssue -> ExactNumberCodec[V, S]:
    if digits_limit <= 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    comptime if S == PreparedNumericScratchPool:
        for index in range(len(constraints)):
            ref predicate = constraints._unsafe_at(index)
            predicate.prepare(controls)
    var ast = SchemaAst.primitive(PrimitiveShape.number, controls)
    var name = writers.checkout()
    var text: SharedPreparedBytes
    try:
        name.extend("exact_json_number".as_bytes())
        text = name^.share(controls)
    except error:
        raise SchemaIssue.backing(error)
    var checked = SchemaShape.checked(ast^, text^, controls)
    ast = SchemaAst.new(checked^, controls)
    try:
        return ExactNumberCodec[V, S](
            controls.reserve[PreparedValues[NumericConstraint]]()
            .initialize(constraints^)
            .share(),
            scratch.try_clone(),
            NumericEncoding.prepared(output, parser, controls),
            digits_limit,
            ast^,
        )
    except error:
        raise SchemaIssue.backing(error)


def json_exact_number(
    var constraints: PreparedValues[NumericConstraint],
    digits_limit: Int,
    scratch: PreparedNumericScratchPool,
    output: PreparedBytePool,
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    controls: PreparedMemory,
) raises SchemaIssue -> ExactNumberCodec[JsonExactNumber]:
    return _make[JsonExactNumber](
        constraints^, digits_limit, scratch, output, parser, writers, controls
    )


def json_exact_number(
    var constraints: PreparedValues[NumericConstraint],
    digits_limit: Int,
    controls: PreparedMemory,
) raises SchemaIssue -> ExactNumberCodec[
    JsonExactNumber, OrdinaryNumericScratch
]:
    if digits_limit <= 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var scratch: OrdinaryNumericScratch
    try:
        scratch = OrdinaryNumericScratch(controls.try_clone())
    except error:
        raise SchemaIssue.backing(error)
    return _make_owned[JsonExactNumber](
        constraints^, digits_limit, scratch, controls
    )


def _make_owned[
    V: _ExactValue, S: NumericScratchSource
](
    var constraints: PreparedValues[NumericConstraint],
    digits_limit: Int,
    scratch: S,
    controls: PreparedMemory,
) raises SchemaIssue -> ExactNumberCodec[V, S]:
    if digits_limit <= 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    comptime if S == PreparedNumericScratchPool:
        for index in range(len(constraints)):
            constraints._unsafe_at(index).prepare(controls)
    var ast = SchemaAst.primitive(PrimitiveShape.number, controls)
    var shape = SchemaShape.checked_named(ast^, "exact_json_number", controls)
    ast = SchemaAst.new(shape^, controls)
    try:
        var owner = (
            controls.reserve[PreparedValues[NumericConstraint]]()
            .initialize(constraints^)
            .share()
        )
        return ExactNumberCodec[V, S](
            owner^,
            scratch.try_clone(),
            NumericEncoding.ordinary(controls),
            digits_limit,
            ast^,
        )
    except error:
        raise SchemaIssue.backing(error)


def json_prepared_exact_number(
    var constraints: PreparedValues[NumericConstraint],
    digits_limit: Int,
    scratch: PreparedNumericScratchPool,
    controls: PreparedMemory,
) raises SchemaIssue -> ExactNumberCodec[PreparedJsonExactNumber]:
    return _make_owned[PreparedJsonExactNumber](
        constraints^, digits_limit, scratch, controls
    )


def json_prepared_exact_number(
    var constraints: PreparedValues[NumericConstraint],
    digits_limit: Int,
    scratch: PreparedNumericScratchPool,
    output: PreparedBytePool,
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    controls: PreparedMemory,
) raises SchemaIssue -> ExactNumberCodec[PreparedJsonExactNumber]:
    return _make[PreparedJsonExactNumber](
        constraints^, digits_limit, scratch, output, parser, writers, controls
    )


def json_exact_number(
    var constraints: PreparedValues[NumericConstraint],
    digits_limit: Int,
    output: PreparedBytePool,
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    controls: PreparedMemory,
) raises SchemaIssue -> ExactNumberCodec[
    JsonExactNumber, OrdinaryNumericScratch
]:
    var scratch: OrdinaryNumericScratch
    try:
        scratch = OrdinaryNumericScratch(controls.try_clone())
    except error:
        raise SchemaIssue.backing(error)
    return _make[JsonExactNumber](
        constraints^, digits_limit, scratch, output, parser, writers, controls
    )
