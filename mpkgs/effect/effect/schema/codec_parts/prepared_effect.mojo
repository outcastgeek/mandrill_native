"""Native prepared-collection adaptation of genuine contextual directions."""
from ..effect import ContextualCodec
from ..prepared_codec import PreparedCodec
from ..ast import HasSchemaAst, SchemaAst
from ..context import ParseContext
from ..issue import SchemaIssue
from ..owned_writer import JsonWriter
from ...core.computation import Effect, EffectConstruction
from ...memory.storage import MemoryError


@fieldwise_init
struct PreparedEffectCodec[C: ContextualCodec & HasSchemaAst](PreparedCodec):
    comptime A = Self.C.A
    comptime Encoded = Self.C.Encoded
    comptime Error = SchemaIssue
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var codec: Self.C

    def ast(ref self) -> ref[self] SchemaAst:
        return self.codec.ast()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.codec.try_clone())

    def map_schema_issue(self, var issue: SchemaIssue) -> SchemaIssue:
        return issue^

    def has_validator(self) -> Bool:
        return self.codec.has_validator()

    def has_default_validator(self) -> Bool:
        return self.codec.has_default_validator()

    def has_writer(self) -> Bool:
        return self.codec.has_writer()

    def validate_default_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self.codec.validate_default_in_ref(value, context)

    def decode(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        construction: EffectConstruction[SchemaIssue, Self.DecodeEnv],
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        try:
            var memory = construction.memory().try_clone()
            return self.codec.decode_in(value^, context^, memory)
        except error:
            return .construction_refused(construction, error^)

    def encode(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[SchemaIssue, Self.EncodeEnv],
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        try:
            var memory = construction.memory().try_clone()
            return self.codec.encode_in(value^, context^, memory)
        except error:
            return .construction_refused(construction, error^)

    def validate(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[SchemaIssue, Self.EncodeEnv],
    ) -> Effect[Self.A, SchemaIssue, Self.EncodeEnv]:
        try:
            var memory = construction.memory().try_clone()
            return self.codec.validate_in(value^, context^, memory)
        except error:
            return .construction_refused(construction, error^)

    def write(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        construction: EffectConstruction[SchemaIssue, Self.EncodeEnv],
    ) -> Effect[JsonWriter, SchemaIssue, Self.EncodeEnv]:
        try:
            var memory = construction.memory().try_clone()
            return self.codec.write_into_once(value^, writer^, memory)
        except error:
            return .construction_refused(construction, error^)
