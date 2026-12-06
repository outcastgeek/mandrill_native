"""Typed borrowed codec directions and independent validation/writer roles."""
from .context import ParseContext
from .issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ..encoding.bytes import PreparedBytes
from ..memory.storage import MemoryError


trait PureCodec(Deinitable, Movable):
    comptime A: Movable & Deinitable
    comptime Encoded: Movable & Deinitable

    def decode(
        self, value: Self.Encoded, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        ...

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> Self.Encoded:
        ...


trait ReusablePureCodec(PureCodec):
    """Checked descriptor retention; application payloads need no Copyable."""

    def try_clone(self) raises MemoryError -> Self:
        ...

    def decode_in_ref(
        self, value: Self.Encoded, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        if context:
            return self.decode(value, context.value())
        comptime if conforms_to(Self, RawPureCodec):
            return self.decode_callback_ref(value, context)
        elif conforms_to(Self, UnconfiguredCodec):
            return self.decode_unconfigured(value)
        else:
            raise SchemaIssue(SchemaIssueKind.unsupported_representation)

    def encode_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.Encoded:
        if context:
            return self.encode(value, context.value())
        comptime if conforms_to(Self, RawPureCodec):
            return self.encode_callback_ref(value, context)
        elif conforms_to(Self, UnconfiguredCodec):
            return self.encode_unconfigured(value)
        else:
            raise SchemaIssue(SchemaIssueKind.unsupported_representation)

    def decode_ref(self, value: Self.Encoded) raises SchemaIssue -> Self.A:
        var context: Optional[ParseContext] = None
        return self.decode_in_ref(value, context)

    def encode_ref(self, value: Self.A) raises SchemaIssue -> Self.Encoded:
        var context: Optional[ParseContext] = None
        return self.encode_in_ref(value, context)

    def validate_default_ref(self, value: Self.A) raises SchemaIssue:
        var context: Optional[ParseContext] = None
        self.validate_in_ref(value, context)

    def validate_ref(self, value: Self.A) raises SchemaIssue:
        if self.has_type_validator():
            self.validate_default_ref(value)
        else:
            _ = self.encode_ref(value)

    def has_type_validator(self) -> Bool:
        return conforms_to(Self, ValidatingCodec)

    def validate_ref(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        comptime if conforms_to(Self, ValidatingCodec):
            self.validate(value, context)
        else:
            context.visit()
            raise SchemaIssue(SchemaIssueKind.missing_validator)

    def validate_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            comptime if conforms_to(Self, RawPureCodec):
                context.value().visit()
                self.validate_callback_ref(value, context)
            else:
                self.validate_ref(value, context.value())
            return
        comptime if conforms_to(Self, RawPureCodec):
            self.validate_callback_ref(value, context)
            return
        elif conforms_to(Self, UnconfiguredValidatingCodec):
            self.validate_unconfigured(value)
            return
        raise SchemaIssue(SchemaIssueKind.missing_validator)

    def has_equivalence(self) -> Bool:
        return conforms_to(Self, EquivalenceCodec)

    def try_equivalent(self, left: Self.A, right: Self.A) -> Optional[Bool]:
        comptime if conforms_to(Self, EquivalenceCodec):
            return self.equivalent(left, right)
        return None

    def has_writer(self) -> Bool:
        return conforms_to(Self, JsonWritingCodec)

    def write_raw_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        comptime if conforms_to(Self, JsonWritingCodec):
            self.write_into(value, writer)
        else:
            raise _writer_issue()

    def write_json_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        if not self.has_writer():
            raise _writer_issue()
        var boundary = writer.boundary()
        try:
            self.write_raw_ref(value, writer)
            writer.complete_value(boundary)
        except issue:
            writer.poison()
            raise issue^


trait ValidatingCodec(PureCodec):
    """A genuine independent validator; encoding does not imply this witness."""

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        ...


trait WritingCodec(PureCodec):
    """A genuine direct writer; no fallback to ordinary encoding is inferred."""

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        ...


trait UnconfiguredCodec(ReusablePureCodec):
    """Directions without traversal policy; physical ownership stays selected.
    """

    def decode_unconfigured(
        self, value: Self.Encoded
    ) raises SchemaIssue -> Self.A:
        ...

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> Self.Encoded:
        ...


trait UnconfiguredValidatingCodec(UnconfiguredCodec, ValidatingCodec):
    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        ...


trait EquivalenceCodec(PureCodec):
    """Independent semantic equality of typed values, without encoding replay.
    """

    def equivalent(self, left: Self.A, right: Self.A) -> Bool:
        ...


from .owned_writer import JsonWriter


trait JsonWritingCodec(PureCodec):
    """Independent direct JSON writer; ordinary encoding is not a witness."""

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        ...


trait RawPureCodec(ReusablePureCodec):
    """Genuine borrowed callbacks before the codec's public visit boundary."""

    def decode_callback_ref(
        self, value: Self.Encoded, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        ...

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.Encoded:
        ...

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        raise SchemaIssue(SchemaIssueKind.missing_validator)


def _writer_issue() -> SchemaIssue:
    var issue = SchemaIssue(SchemaIssueKind.unsupported_representation)
    issue.detail = IssueSegment.field("direct_json_writer")
    return issue^
