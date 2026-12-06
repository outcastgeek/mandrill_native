"""Prepared codec roles over the existing selected construction capability."""
from .ast import HasSchemaAst
from .context import ParseContext
from .issue import SchemaIssue, SchemaIssueKind
from .owned_writer import JsonWriter
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..memory.storage import MemoryError
from ..memory.admission import BoundedExit, BoundedFailureReason


trait PreparedCodec(HasSchemaAst):
    comptime A: Movable & Deinitable
    comptime Encoded: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime DecodeEnv: HasMemory
    comptime EncodeEnv: HasMemory

    def try_clone(self) raises MemoryError -> Self:
        ...

    def map_schema_issue(self, var issue: SchemaIssue) -> Self.Error:
        ...

    def has_validator(self) -> Bool:
        return False

    def has_default_validator(self) -> Bool:
        return False

    def has_writer(self) -> Bool:
        return False

    def validate_default_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises Self.Error:
        raise self.map_schema_issue(
            SchemaIssue(SchemaIssueKind.missing_validator)
        )

    def decode(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.DecodeEnv]:
        ...

    def encode(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.Encoded, Self.Error, Self.EncodeEnv]:
        ...

    def validate(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.EncodeEnv]:
        var codec: Self
        try:
            codec = self.try_clone()
        except error:
            return Effect[
                Self.A, Self.Error, Self.EncodeEnv
            ].construction_refused(construction, error^)
        return Effect[
            Self.A, Self.Error, Self.EncodeEnv
        ].leaf_once_bounded_with_storage[
            _MissingValidation[Self], 0, _missing_validation[Self]
        ](
            construction, _MissingValidation(codec^, value^, context^)
        )

    def write(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[JsonWriter, Self.Error, Self.EncodeEnv]:
        var codec: Self
        try:
            codec = self.try_clone()
        except error:
            return Effect[
                JsonWriter, Self.Error, Self.EncodeEnv
            ].construction_refused(construction, error^)
        return Effect[
            JsonWriter, Self.Error, Self.EncodeEnv
        ].leaf_once_bounded_with_storage[
            _MissingWriter[Self], 0, _missing_writer[Self]
        ](
            construction, _MissingWriter(codec^, value^, writer^)
        )


@fieldwise_init
struct _MissingValidation[C: PreparedCodec](Movable):
    var codec: Self.C
    var value: Self.C.A
    var context: Optional[ParseContext]


def _missing_validation[
    C: PreparedCodec
](
    var capture: _MissingValidation[C], mut environment: C.EncodeEnv
) -> BoundedExit[C.A, C.Error, 0]:
    return BoundedExit[C.A, C.Error, 0].failure(
        BoundedFailureReason[C.Error, 0].expected(
            capture.codec.map_schema_issue(
                SchemaIssue(SchemaIssueKind.missing_validator)
            )
        )
    )


@fieldwise_init
struct _MissingWriter[C: PreparedCodec](Movable):
    var codec: Self.C
    var value: Self.C.A
    var writer: JsonWriter


def _missing_writer[
    C: PreparedCodec
](var capture: _MissingWriter[C], mut environment: C.EncodeEnv) -> BoundedExit[
    JsonWriter, C.Error, 0
]:
    return BoundedExit[JsonWriter, C.Error, 0].failure(
        BoundedFailureReason[C.Error, 0].expected(
            capture.codec.map_schema_issue(
                SchemaIssue(SchemaIssueKind.missing_writer)
            )
        )
    )
