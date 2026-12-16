"""Directional element adapter for one ordinary collection graph implementation."""
from ..prepared_codec import PreparedCodec
from ..effect import ContextualCodec
from ..ast import HasSchemaAst, SchemaAst
from ..context import ParseContext
from ..issue import SchemaIssue
from ..owned_writer import JsonWriter
from ...core.computation import Effect, EffectConstruction
from ...memory.storage import MemoryError
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


trait CollectionElement(PreparedCodec):
    comptime schema: Bool

    def map_decode_issue(self, var issue: SchemaIssue) -> Self.Error:
        ...

    def map_encode_issue(self, var issue: SchemaIssue) -> Self.Error:
        ...


@fieldwise_init
struct SchemaElement[C: ContextualCodec & HasSchemaAst](
    CollectionElement, UnsafeAuditedCapture
):
    comptime schema = True
    comptime A = Self.C.A
    comptime Encoded = Self.C.Encoded
    comptime Error = SchemaIssue
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var codec: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.codec.try_clone())

    def ast(ref self) -> ref[self] SchemaAst:
        return self.codec.ast()

    def map_schema_issue(self, var issue: SchemaIssue) -> SchemaIssue:
        return issue^

    def map_decode_issue(self, var issue: SchemaIssue) -> SchemaIssue:
        return issue^

    def map_encode_issue(self, var issue: SchemaIssue) -> SchemaIssue:
        return issue^

    def has_validator(self) -> Bool:
        return self.codec.has_validator()

    def has_writer(self) -> Bool:
        return self.codec.has_writer()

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
