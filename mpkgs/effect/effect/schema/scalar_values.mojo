"""R-backed byte, stable-key and exact literal JSON codecs."""
from .codec import (
    ReusablePureCodec,
    ValidatingCodec,
    WritingCodec,
    UnconfiguredValidatingCodec,
    RawPureCodec,
    EquivalenceCodec,
    JsonWritingCodec,
)
from .owned_writer import JsonWriter
from .json import JsonValue, ValueKind, PreparedJsonParserPool
from .writer import PreparedJsonWriterPool, emit, write_json
from .context import ParseContext, ParsePolicy
from .document import (
    PreparedJsonDocument,
    admit_document,
    admit_document_unconfigured,
    growing_document,
)
from ..encoding.schema_binary.numeric import NumberText
from .kinds import value_kind
from .issue import SchemaIssue, SchemaIssueKind, IssueSegment, SchemaResource
from .ast import SchemaAst, SchemaShape, PrimitiveShape, HasSchemaAst
from .prepared_array import PreparedJsonArray, PreparedJsonArrayPool
from ..memory.storage import PreparedMemory, MemoryError
from ..encoding.bytes import PreparedBytes, SharedPreparedBytes
from ..encoding.owned import EncodingBytes
from ..data.primary_key import StableKey, KeyDomain
from .collections.array import at_index


def _width(
    count: Int, maximum: Optional[Int], context: ParseContext
) raises SchemaIssue:
    if count > context.policy.limits.collection:
        var issue = SchemaIssue(
            SchemaIssueKind.resource_demand,
            0,
            context.policy.limits.collection,
            count,
        )
        issue.resource = SchemaResource.Width
        raise issue^
    if maximum and count > maximum.value():
        raise SchemaIssue.limit(SchemaResource.Width)


def _write_bytes(
    bytes: Span[mut=False, UInt8, _], mut output: PreparedBytes, maximum: Int
) raises SchemaIssue:
    var start = len(output)
    output.clear_write_error()
    try:
        emit(output, UInt8(91))
        for index in range(len(bytes)):
            if index:
                emit(output, UInt8(44))
            UInt64(bytes[index]).write_to(output)
        emit(output, UInt8(93))
        try:
            output.check_write()
        except error:
            raise SchemaIssue.backing(error)
        if len(output) - start > maximum:
            raise SchemaIssue(
                SchemaIssueKind.byte_limit, 0, maximum, len(output) - start
            )
    except issue:
        try:
            output.truncate(start)
        except:
            pass
        output.clear_write_error()
        raise issue^


def _make_bytes(
    bytes: Span[mut=False, UInt8, _], mut document: PreparedJsonDocument
) raises SchemaIssue -> Int:
    var root = document.make(
        ValueKind.array, 1, Span[mut=False, UInt8, ImmStaticOrigin]()
    )
    document.preflight_array(root, len(bytes))
    for byte in bytes:
        var text = NumberText()
        UInt64(byte).write_to(text)
        var child = document.make(ValueKind.number, 2, text.as_slice())
        document.append(root, child, Span[mut=False, UInt8, ImmStaticOrigin]())
    return root


@fieldwise_init
struct BytesCodec(
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
):
    comptime A = PreparedJsonArray[UInt8]
    comptime Encoded = JsonValue
    var arrays: PreparedJsonArrayPool[UInt8]
    var parser: PreparedJsonParserPool
    var policy: Optional[ParsePolicy]
    var maximum: Optional[Int]
    var _ast: SchemaAst

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.arrays.try_clone(),
            self.parser.try_clone(),
            self.policy,
            self.maximum,
            self._ast.try_clone(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self._decode_configured(value, context)

    def _decode_configured(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        if value.kind() == ValueKind.array:
            _width(value.count(), self.maximum, context)
        return self.decode_unconfigured(value)

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        if context:
            return self._decode_configured(value, context.value())
        return self.decode_unconfigured(value)

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        if value.kind() != ValueKind.array:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.array,
                value_kind(value),
            )
        var count = value.count()
        if self.maximum and count > self.maximum.value():
            raise SchemaIssue.limit(SchemaResource.Width)
        var output: Self.A
        try:
            output = self.arrays.reserve()
            if count > output.capacity():
                raise MemoryError(MemoryError.NoSlot, count, output.capacity())
        except error:
            raise SchemaIssue.backing(error)
        var cursor = value.view().first_child()
        for index in range(count):
            var byte: UInt64
            try:
                if not cursor:
                    raise SchemaIssue(
                        SchemaIssueKind.collection_limit, 0, count, index
                    )
                var child = cursor.value()
                cursor = child.next_sibling()
                if child.kind() != ValueKind.number:
                    raise SchemaIssue(
                        SchemaIssueKind.type_mismatch,
                        0,
                        ValueKind.integer,
                        child.kind(),
                    )
                byte = child.as_u64()
                if byte > 255:
                    raise SchemaIssue(
                        SchemaIssueKind.integer_range,
                        0,
                        255,
                        Int(min(byte, UInt64(Int.max))),
                    )
            except issue:
                raise at_index(issue^, index, self.parser._controls)
            try:
                output.append(UInt8(byte))
            except error:
                raise SchemaIssue.backing(error)
        return output^

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        if self.maximum and len(value) > self.maximum.value():
            raise SchemaIssue.limit(SchemaResource.Width)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            _width(len(value), self.maximum, context.value())
        else:
            self.validate_unconfigured(value)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        self.validate_unconfigured(value)
        var document: PreparedJsonDocument
        if self.policy:
            document = admit_document(self.parser, self.policy.value())
        else:
            document = admit_document_unconfigured(self.parser)
        var root = _make_bytes(value.as_slice(), document)
        return document^.finish(root)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        self.validate_unconfigured(value)
        writer.begin_array()
        for byte in value.as_slice():
            writer.u64(UInt64(byte))
        writer.end_array()

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        _width(len(value), self.maximum, context)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        self.validate(value, context)
        _write_bytes(value.as_slice(), output, context.policy.limits.bytes)

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self._encode_configured(value, context)

    def _encode_configured(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        _width(len(value), self.maximum, context)
        var document = admit_document(self.parser, context.policy)
        var root = _make_bytes(value.as_slice(), document)
        return document^.finish(root)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        if context:
            return self._encode_configured(value, context.value())
        return self.encode_unconfigured(value)


def json_prepared_bytes(
    arrays: PreparedJsonArrayPool[UInt8],
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    maximum: Optional[Int] = None,
) raises SchemaIssue -> BytesCodec:
    if maximum and maximum.value() <= 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var primitive = SchemaAst.primitive(
        PrimitiveShape.integer, parser._controls
    )
    var element = SchemaAst.new(
        SchemaShape.integer_range(primitive^, 0, 255, parser._controls),
        parser._controls,
    )
    var ast = SchemaAst.new(
        SchemaShape.sequence(element^, maximum, parser._controls),
        parser._controls,
    )
    try:
        return BytesCodec(
            arrays.try_clone(),
            parser.try_clone().with_writers(writers.try_clone()),
            None,
            maximum,
            ast^,
        )
    except error:
        raise SchemaIssue.backing(error)


def json_prepared_bytes(
    arrays: PreparedJsonArrayPool[UInt8],
    parser: PreparedJsonParserPool,
    policy: ParsePolicy,
    maximum: Optional[Int] = None,
) raises SchemaIssue -> BytesCodec:
    if maximum and maximum.value() <= 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var primitive = SchemaAst.primitive(
        PrimitiveShape.integer, parser._controls
    )
    var element = SchemaAst.new(
        SchemaShape.integer_range(primitive^, 0, 255, parser._controls),
        parser._controls,
    )
    var ast = SchemaAst.new(
        SchemaShape.sequence(element^, maximum, parser._controls),
        parser._controls,
    )
    try:
        return BytesCodec(
            arrays.try_clone(), parser.try_clone(), policy, maximum, ast^
        )
    except error:
        raise SchemaIssue.backing(error)


@fieldwise_init
struct OrdinaryBytesCodec(
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
):
    comptime A = EncodingBytes
    comptime Encoded = JsonValue
    var memory: PreparedMemory
    var maximum: Optional[Int]
    var _ast: SchemaAst

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.memory.try_clone(), self.maximum, self._ast.try_clone()
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        if value.kind() != ValueKind.array:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.array,
                value_kind(value),
            )
        var count = value.count()
        if self.maximum and count > self.maximum.value():
            raise SchemaIssue.limit(SchemaResource.Width)
        var result: EncodingBytes
        try:
            result = EncodingBytes(self.memory)
            result.reserve_exact(count)
        except error:
            raise SchemaIssue.backing(error)
        var cursor = value.view().first_child()
        for index in range(count):
            var number: UInt64
            try:
                if not cursor:
                    raise SchemaIssue(
                        SchemaIssueKind.collection_limit, 0, count, index
                    )
                var child = cursor.value()
                cursor = child.next_sibling()
                if child.kind() != ValueKind.number:
                    raise SchemaIssue(
                        SchemaIssueKind.type_mismatch,
                        0,
                        ValueKind.integer,
                        child.kind(),
                    )
                number = child.as_u64()
                if number > 255:
                    raise SchemaIssue(SchemaIssueKind.integer_range)
            except issue:
                raise at_index(issue^, index, self.memory)
            try:
                result.append(UInt8(number))
            except error:
                raise SchemaIssue.backing(error)
        return result^

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self._decode_configured(value, context)

    def _decode_configured(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        if value.kind() == ValueKind.array:
            _width(value.count(), self.maximum, context)
        return self.decode_unconfigured(value)

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        if context:
            return self._decode_configured(value, context.value())
        return self.decode_unconfigured(value)

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        if self.maximum and len(value) > self.maximum.value():
            raise SchemaIssue.limit(SchemaResource.Width)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            _width(len(value), self.maximum, context.value())
        else:
            self.validate_unconfigured(value)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        _width(len(value), self.maximum, context)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        self.validate_unconfigured(value)
        var document = growing_document(self.memory)
        var root = _make_bytes(value.as_slice(), document)
        return document^.finish(root)

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self._encode_configured(value, context)

    def _encode_configured(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        _width(len(value), self.maximum, context)
        return self.encode_unconfigured(value)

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
        self.validate(value, context)
        _write_bytes(value.as_slice(), output, context.policy.limits.bytes)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        self.validate_unconfigured(value)
        writer.begin_array()
        for byte in value.as_slice():
            writer.u64(UInt64(byte))
        writer.end_array()


def json_bytes(
    memory: PreparedMemory,
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    maximum: Optional[Int] = None,
) raises SchemaIssue -> OrdinaryBytesCodec:
    return json_bytes(memory, maximum)


def json_bytes(
    memory: PreparedMemory, maximum: Optional[Int] = None
) raises SchemaIssue -> OrdinaryBytesCodec:
    if maximum and maximum.value() <= 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var primitive = SchemaAst.primitive(PrimitiveShape.integer, memory)
    var element = SchemaAst.new(
        SchemaShape.integer_range(primitive^, 0, 255, memory), memory
    )
    var ast = SchemaAst.new(
        SchemaShape.sequence(element^, maximum, memory), memory
    )
    try:
        return OrdinaryBytesCodec(memory.try_clone(), maximum, ast^)
    except error:
        raise SchemaIssue.backing(error)


@fieldwise_init
struct StableKeyCodec[D: KeyDomain](
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
):
    comptime A = StableKey[Self.D]
    comptime Encoded = JsonValue
    var bytes: OrdinaryBytesCodec
    var memory: PreparedMemory
    var _ast: SchemaAst

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.bytes.try_clone(),
            self.memory.try_clone(),
            self._ast.try_clone(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        writer.begin_array()
        for byte in value.as_bytes():
            writer.u64(UInt64(byte))
        writer.end_array()

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        pass

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        pass

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        var document = growing_document(self.memory)
        var root = _make_bytes(value.as_bytes(), document)
        return document^.finish(root)

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        var bytes = self.bytes.decode_unconfigured(value)
        return self._from_bytes(bytes.as_slice())

    def _from_bytes(
        self, bytes: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Self.A:
        try:
            return Self.A.from_encoded(bytes, self.memory)
        except error:
            if error.memory:
                raise SchemaIssue.backing(error.memory.take())
            var issue = SchemaIssue(SchemaIssueKind.invalid_value)
            issue.detail = IssueSegment.field("stable_key_encoding")
            raise issue^

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self.decode_unconfigured(value)

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        return self.decode_unconfigured(value)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        self.validate(value, context)
        _write_bytes(value.as_bytes(), output, context.policy.limits.bytes)

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self.encode_unconfigured(value)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        return self.encode_unconfigured(value)


def json_stable_key[
    D: KeyDomain
](
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    memory: PreparedMemory,
) raises SchemaIssue -> StableKeyCodec[D]:
    return json_stable_key[D](memory)


def json_stable_key[
    D: KeyDomain
](memory: PreparedMemory) raises SchemaIssue -> StableKeyCodec[D]:
    var bytes = json_bytes(memory)
    var selected: PreparedMemory
    try:
        selected = memory.try_clone()
    except error:
        raise SchemaIssue.backing(error)
    var source: SchemaAst
    try:
        source = bytes.ast().try_clone()
    except error:
        raise SchemaIssue.backing(error)
    var ast = SchemaAst.new(
        SchemaShape.checked_named(source^, "stable_key_encoding", memory),
        memory,
    )
    return StableKeyCodec[D](bytes^, selected^, ast^)


@fieldwise_init
struct LiteralCodec(
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
):
    comptime A = NoneType
    comptime Encoded = JsonValue
    var template: JsonValue
    var memory: PreparedMemory
    var _ast: SchemaAst

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.template.try_clone(),
            self.memory.try_clone(),
            self._ast.try_clone(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> NoneType:
        context.visit()
        return self.decode_unconfigured(value)

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> NoneType:
        return self.decode_unconfigured(value)

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> NoneType:
        from .numbers.literal import literal_equal

        if not literal_equal(value, self.template):
            raise SchemaIssue(SchemaIssueKind.literal)
        return None

    def encode(
        self, value: NoneType, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self.encode_unconfigured(value)

    def encode_callback_ref(
        self, value: NoneType, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        return self.encode_unconfigured(value)

    def encode_unconfigured(
        self, value: NoneType
    ) raises SchemaIssue -> JsonValue:
        try:
            return self.template.try_clone()
        except error:
            raise SchemaIssue.backing(error)

    def validate(
        self, value: NoneType, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()

    def validate_unconfigured(self, value: NoneType) raises SchemaIssue:
        pass

    def validate_callback_ref(
        self, value: NoneType, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        pass

    def write_into(
        self, value: NoneType, mut writer: JsonWriter
    ) raises SchemaIssue:
        writer.tree(self.template)

    def write(
        self,
        value: NoneType,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        context.visit()
        write_json(
            self.template, output, self.memory, context.policy.limits.bytes
        )


def json_literal(
    value: JsonValue, writers: PreparedJsonWriterPool
) raises SchemaIssue -> LiteralCodec:
    return json_literal(value, writers._scratch)


def json_literal(
    value: JsonValue, memory: PreparedMemory
) raises SchemaIssue -> LiteralCodec:
    var ast = SchemaAst.new(SchemaShape.literal(value), memory)
    try:
        return LiteralCodec(value.try_clone(), memory.try_clone(), ast^)
    except error:
        raise SchemaIssue.backing(error)


def json_prepared_literal(
    value: JsonValue,
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
    policy: ParsePolicy,
) raises SchemaIssue -> LiteralCodec:
    return json_prepared_literal(value, parser, policy)


def json_prepared_literal(
    value: JsonValue, parser: PreparedJsonParserPool, policy: ParsePolicy
) raises SchemaIssue -> LiteralCodec:
    # Copy into a physically distinct prepared template at construction. Decode
    # compares the supplied literal; encode shares only this admitted template.
    var document = admit_document(parser, policy)
    var root = document.copy_value(value)
    var template = document^.finish(root)
    var ast = SchemaAst.new(SchemaShape.literal(value), parser._controls)
    try:
        return LiteralCodec(template^, parser._controls.try_clone(), ast^)
    except error:
        raise SchemaIssue.backing(error)
