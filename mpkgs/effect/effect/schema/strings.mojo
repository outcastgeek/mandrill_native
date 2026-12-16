"""Ordinary UTF-8 strings own selected R bytes independently of JSON documents."""
from .codec import (
    UnconfiguredValidatingCodec,
    RawPureCodec,
    WritingCodec,
    EquivalenceCodec,
    JsonWritingCodec,
)
from .json import JsonValue, ValueKind, PreparedJsonParserPool, _equal
from .document import (
    admit_document,
    admit_document_unconfigured,
    growing_document,
)
from .context import ParseContext
from .kinds import value_kind
from .issue import SchemaIssue, SchemaIssueKind, IssueSegment
from .validation import _scalars
from .writer import PreparedJsonWriterPool, write_string
from .owned_writer import JsonWriter
from .ast import HasSchemaAst, SchemaAst, PrimitiveShape
from ..encoding.owned import EncodingBytes
from ..encoding.bytes import PreparedBytes
from ..memory.storage import PreparedMemory, SharedSlot, MemoryError
from ..core.capture import UnsafeAuditedCapture
from std.collections.string import StringSpan


struct SchemaString(Movable, UnsafeAuditedCapture):
    """Validated immutable UTF-8, retaining its R allocation rather than a document.
    """

    var _owner: SharedSlot[EncodingBytes]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The only retained state is checked immutable UTF-8 in an owning R cell.
        pass

    def __init__(out self, *, var unsafe_owner: SharedSlot[EncodingBytes]):
        """Unsafe: transfer immutable validated UTF-8 with no mutable aliases.
        """
        self._owner = unsafe_owner^

    @staticmethod
    def from_text(
        text: StringSpan, memory: PreparedMemory
    ) raises MemoryError -> Self:
        var bytes = EncodingBytes(memory)
        bytes.reserve_exact(len(text.as_bytes()))
        bytes.extend(text.as_bytes())
        return Self(
            unsafe_owner=memory.reserve[EncodingBytes]()
            .initialize(bytes^)
            .share()
        )

    @staticmethod
    def from_utf8[
        origin: ImmOrigin
    ](
        bytes: Span[mut=False, UInt8, origin], memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        var text: StringSpan[origin]
        try:
            text = StringSpan(from_utf8=bytes)
        except error:
            raise SchemaIssue(SchemaIssueKind.invalid_utf8, error.valid_up_to())
        try:
            return Self.from_text(text, memory)
        except error:
            raise SchemaIssue.backing(error)

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_owner=self._owner.try_clone())

    def as_span(self) -> Span[mut=False, UInt8, origin_of(self)]:
        var bytes = self._owner.value().as_slice()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr())
            ),
            length=len(bytes),
        )

    def as_str(self) -> StringSpan[origin_of(self)]:
        return StringSpan(unsafe_from_utf8=self.as_span())

    def equals(self, other: Self) -> Bool:
        return _equal(self.as_span(), other.as_span())

    def segment(self, kind: Int = 0) raises MemoryError -> IssueSegment:
        var result = IssueSegment.field("")
        result.kind = kind
        result._ordinary = self._owner.try_clone()
        return result^


@fieldwise_init
struct OwnedStringCodec(
    EquivalenceCodec,
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
):
    comptime A = SchemaString
    comptime Encoded = JsonValue
    var memory: PreparedMemory
    var _ast: SchemaAst

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.memory.try_clone(), self._ast.try_clone())

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> SchemaString:
        if value.kind() != ValueKind.string:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.string,
                value_kind(value),
            )
        return SchemaString.from_utf8(value.text(), self.memory)

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> SchemaString:
        context.visit()
        return self._decode_configured(value, context)

    def _decode_configured(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> SchemaString:
        if value.kind() == ValueKind.string and context._schema_policy:
            _scalars(value.text(), context._schema_policy.value().string_length)
        return self.decode_unconfigured(value)

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> SchemaString:
        if context:
            return self._decode_configured(value, context.value())
        return self.decode_unconfigured(value)

    def encode_unconfigured(
        self, value: SchemaString
    ) raises SchemaIssue -> JsonValue:
        var document = growing_document(self.memory)
        var root = document.make(ValueKind.string, 1, value.as_span())
        return document^.finish(root)

    def encode(
        self, value: SchemaString, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self._encode_configured(value, context)

    def _encode_configured(
        self, value: SchemaString, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        if context._schema_policy:
            _scalars(
                value.as_span(), context._schema_policy.value().string_length
            )
        return self.encode_unconfigured(value)

    def encode_callback_ref(
        self, value: SchemaString, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        if context:
            return self._encode_configured(value, context.value())
        return self.encode_unconfigured(value)

    def validate_unconfigured(self, value: SchemaString) raises SchemaIssue:
        pass

    def validate_callback_ref(
        self, value: SchemaString, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context and context.value()._schema_policy:
            _scalars(
                value.as_span(),
                context.value()._schema_policy.value().string_length,
            )

    def validate(
        self, value: SchemaString, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        if context._schema_policy:
            _scalars(
                value.as_span(), context._schema_policy.value().string_length
            )

    def write(
        self,
        value: SchemaString,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        self.validate(value, context)
        var start = len(output)
        output.clear_write_error()
        try:
            write_string(
                value.as_span(), output, context.policy.limits.bytes, start
            )
            try:
                output.check_write()
            except error:
                raise SchemaIssue.backing(error)
        except issue:
            try:
                output.truncate(start)
            except:
                pass
            output.clear_write_error()
            raise issue^

    def write_into(
        self, value: SchemaString, mut writer: JsonWriter
    ) raises SchemaIssue:
        writer.string(value.as_str())

    def equivalent(self, left: SchemaString, right: SchemaString) -> Bool:
        return left.equals(right)


def json_owned_string(
    memory: PreparedMemory,
    parser: PreparedJsonParserPool,
    writers: PreparedJsonWriterPool,
) raises SchemaIssue -> OwnedStringCodec:
    return json_owned_string(memory)


def json_owned_string(
    memory: PreparedMemory,
) raises SchemaIssue -> OwnedStringCodec:
    var ast = SchemaAst.primitive(PrimitiveShape.string, memory)
    try:
        return OwnedStringCodec(memory.try_clone(), ast^)
    except error:
        raise SchemaIssue.backing(error)
