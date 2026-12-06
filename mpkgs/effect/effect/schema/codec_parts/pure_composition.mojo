"""Named pure refinements and typed bidirectional projections."""
from ..codec import (
    ReusablePureCodec,
    RawPureCodec,
    ValidatingCodec,
    JsonWritingCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec,
)
from ..ast import HasSchemaAst, SchemaAst, SchemaShape
from ..ast_text import SchemaText
from ..context import ParseContext
from ..issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ..owned_writer import JsonWriter
from ...encoding.bytes import SharedPreparedBytes
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError


@fieldwise_init
struct RefinedCodec[C: RawPureCodec & HasSchemaAst, P: def(C.A) -> Bool](
    HasSchemaAst,
    JsonWritingCodec where conforms_to(C, JsonWritingCodec),
    RawPureCodec,
    UnconfiguredCodec where conforms_to(C, UnconfiguredCodec),
    UnconfiguredValidatingCodec where conforms_to(
        C, UnconfiguredValidatingCodec
    ),
    ValidatingCodec where conforms_to(C, ValidatingCodec),
):
    comptime A = Self.C.A
    comptime Encoded = Self.C.Encoded
    var source: Self.C
    var predicate: SharedSlot[Self.P]
    var name: SchemaText
    var metadata: SchemaAst

    @staticmethod
    def new(
        var source: Self.C,
        var name: SchemaText,
        var predicate: Self.P,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        var ast: SchemaAst
        var selected_name: SchemaText
        var selected: SharedSlot[Self.P]
        try:
            ast = source.ast().try_clone()
            selected_name = name.try_clone()
            selected = memory.reserve[Self.P]().initialize(predicate^).share()
        except error:
            raise SchemaIssue.backing(error)
        var shape = SchemaShape.checked(ast^, selected_name^, memory)
        var metadata = source.ast().derive(shape^, memory)
        return Self(source^, selected^, name^, metadata^)

    @staticmethod
    def new_named(
        var source: Self.C,
        name: StringSpan,
        var predicate: Self.P,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        var retained: SchemaText
        try:
            retained = SchemaText.from_text(name, memory)
        except error:
            raise SchemaIssue.backing(error)
        return Self.new(source^, retained^, predicate^, memory)

    def ast(ref self) -> ref[self] SchemaAst:
        return self.metadata

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.source.try_clone(),
            self.predicate.try_clone(),
            self.name.try_clone(),
            self.metadata.try_clone(),
        )

    def _check(self, value: Self.A) raises SchemaIssue:
        if self.predicate.value()(value):
            return
        var issue = SchemaIssue(SchemaIssueKind.invalid_value)
        var name: SchemaText
        try:
            name = self.name.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        issue.detail = IssueSegment.from_schema_text(0, name^)
        raise issue^

    def has_type_validator(self) -> Bool:
        return self.source.has_type_validator()

    def has_writer(self) -> Bool:
        return self.source.has_writer()

    def validate_ref(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        self.source.validate_ref(value, context)
        self._check(value)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self.source.validate_callback_ref(value, context)
        self._check(value)

    def validate_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            context.value().visit()
        self.validate_callback_ref(value, context)

    def write_raw_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        self._check(value)
        self.source.write_json_ref(value, writer)

    def write_json_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        if not self.has_writer():
            raise SchemaIssue(SchemaIssueKind.unsupported_representation)
        var boundary = writer.boundary()
        try:
            self._check(value)
            self.source.write_json_ref(value, writer)
            writer.complete_value(boundary)
        except issue:
            writer.poison()
            raise issue^

    def decode_callback_ref(
        self, value: Self.Encoded, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        var decoded = self.source.decode_in_ref(value, context)
        self._check(decoded)
        return decoded^

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.Encoded:
        self._check(value)
        return self.source.encode_in_ref(value, context)

    def decode(
        self, value: Self.Encoded, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        var decoded = self.source.decode(value, context)
        self._check(decoded)
        return decoded^

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> Self.Encoded:
        context.visit()
        self._check(value)
        return self.source.encode(value, context)

    def decode_unconfigured(
        self, value: Self.Encoded
    ) raises SchemaIssue -> Self.A where conforms_to(Self.C, UnconfiguredCodec):
        var decoded = self.source.decode_unconfigured(value)
        self._check(decoded)
        return decoded^

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> Self.Encoded where conforms_to(
        Self.C, UnconfiguredCodec
    ):
        self._check(value)
        return self.source.encode_unconfigured(value)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue where conforms_to(Self.C, ValidatingCodec):
        self.source.validate(value, context)
        self._check(value)

    def validate_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue where conforms_to(Self.C, UnconfiguredValidatingCodec):
        self.source.validate_unconfigured(value)
        self._check(value)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue where conforms_to(Self.C, JsonWritingCodec):
        self._check(value)
        self.source.write_json_ref(value, writer)


@fieldwise_init
struct _Projection[
    C: ReusablePureCodec,
    B: Movable & Deinitable,
    After: def(var C.A) raises SchemaIssue -> B,
    Before: def(B) raises SchemaIssue -> C.A,
](Movable):
    var after: Self.After
    var before: Self.Before


@fieldwise_init
struct TransformedCodec[
    C: RawPureCodec & HasSchemaAst,
    B: Movable & Deinitable,
    After: def(var C.A) raises SchemaIssue -> B,
    Before: def(B) raises SchemaIssue -> C.A,
](
    HasSchemaAst,
    JsonWritingCodec where conforms_to(C, JsonWritingCodec),
    RawPureCodec,
    UnconfiguredCodec where conforms_to(C, UnconfiguredCodec),
    UnconfiguredValidatingCodec where conforms_to(
        C, UnconfiguredValidatingCodec
    ),
    ValidatingCodec where conforms_to(C, ValidatingCodec),
):
    comptime A = Self.B
    comptime Encoded = Self.C.Encoded
    comptime Projection = _Projection[Self.C, Self.B, Self.After, Self.Before]
    var source: Self.C
    var projection: SharedSlot[Self.Projection]
    var metadata: SchemaAst

    @staticmethod
    def new(
        var source: Self.C,
        var after: Self.After,
        var before: Self.Before,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        var ast: SchemaAst
        var projection: SharedSlot[Self.Projection]
        try:
            ast = source.ast().try_clone()
            projection = (
                memory.reserve[Self.Projection]()
                .initialize(Self.Projection(after^, before^))
                .share()
            )
        except error:
            raise SchemaIssue.backing(error)
        var shape = SchemaShape.encoded_view(ast^, memory)
        var metadata = source.ast().derive(shape^, memory)
        return Self(source^, projection^, metadata^)

    def ast(ref self) -> ref[self] SchemaAst:
        return self.metadata

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.source.try_clone(),
            self.projection.try_clone(),
            self.metadata.try_clone(),
        )

    def has_type_validator(self) -> Bool:
        return self.source.has_type_validator()

    def has_writer(self) -> Bool:
        return self.source.has_writer()

    def validate_ref(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        var projected = self.projection.value().before(value)
        self.source.validate_ref(projected, context)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        var projected = self.projection.value().before(value)
        self.source.validate_in_ref(projected, context)

    def validate_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            self.validate_ref(value, context.value())
            return
        var projected = self.projection.value().before(value)
        self.source.validate_in_ref(projected, context)

    def write_raw_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        var projected = self.projection.value().before(value)
        self.source.write_json_ref(projected, writer)

    def write_json_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        if not self.has_writer():
            raise SchemaIssue(SchemaIssueKind.unsupported_representation)
        var boundary = writer.boundary()
        try:
            var projected = self.projection.value().before(value)
            self.source.write_json_ref(projected, writer)
            writer.complete_value(boundary)
        except issue:
            writer.poison()
            raise issue^

    def decode_callback_ref(
        self, value: Self.Encoded, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        var decoded = self.source.decode_in_ref(value, context)
        return self.projection.value().after(decoded^)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.Encoded:
        var projected = self.projection.value().before(value)
        return self.source.encode_in_ref(projected, context)

    def decode(
        self, value: Self.Encoded, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        var decoded = self.source.decode(value, context)
        return self.projection.value().after(decoded^)

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> Self.Encoded:
        context.visit()
        var projected = self.projection.value().before(value)
        return self.source.encode(projected, context)

    def decode_unconfigured(
        self, value: Self.Encoded
    ) raises SchemaIssue -> Self.A where conforms_to(Self.C, UnconfiguredCodec):
        var decoded = self.source.decode_unconfigured(value)
        return self.projection.value().after(decoded^)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> Self.Encoded where conforms_to(
        Self.C, UnconfiguredCodec
    ):
        var projected = self.projection.value().before(value)
        return self.source.encode_unconfigured(projected)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue where conforms_to(Self.C, ValidatingCodec):
        context.visit()
        var projected = self.projection.value().before(value)
        self.source.validate(projected, context)

    def validate_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue where conforms_to(Self.C, UnconfiguredValidatingCodec):
        var projected = self.projection.value().before(value)
        self.source.validate_unconfigured(projected)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue where conforms_to(Self.C, JsonWritingCodec):
        var projected = self.projection.value().before(value)
        self.source.write_json_ref(projected, writer)
