"""Managed JSON array specialization of the owned prepared sequence graph."""
from ..prepared_codec import PreparedCodec
from ..ast import SchemaAst
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue
from ..issue_memory import PreparedIssueMemory
from ..validation_pool import PreparedJsonValidationPool
from ..json import PreparedJsonParserPool
from ..prepared_array import PreparedJsonArray, PreparedJsonArrayPool
from ..owned_writer import JsonWriter
from ...core.computation import Effect, EffectConstruction
from ...core.outcome import Outcome
from ...core.capture import UnsafeAuditedCapture
from ...memory.storage import PreparedMemory, MemoryError
from .sequence import (
    PreparedJsonSequenceRepresentation,
    PreparedJsonSequenceCursor,
    PreparedJsonSequenceWriteAdmission,
)
from .operations import (
    PreparedSequenceOperationCapacity,
    PreparedSequenceOperationPool,
    PreparedSequenceCodecResources,
)
from .effect_sequence import (
    PreparedSequenceCodec,
    _IdentityMap,
    _IdentityClassify,
    _SchemaIdentityMap,
    _SchemaIdentityClassify,
)
from std.builtin.rebind import rebind_var


@fieldwise_init
struct PreparedArrayOperationCapacity(ImplicitlyCopyable):
    var operations: Int

    def demand[A: Movable & Deinitable](self) raises MemoryError -> Int:
        return PreparedSequenceOperationCapacity(self.operations).demand[
            A, PreparedJsonSequenceCursor, PreparedJsonSequenceWriteAdmission
        ]()


comptime PreparedArrayOperationPool[
    A: Movable & Deinitable
] = PreparedSequenceOperationPool[
    A, PreparedJsonSequenceCursor, PreparedJsonSequenceWriteAdmission
]


@fieldwise_init
struct PreparedJsonArrayCodecResources[A: Movable & Deinitable](Movable):
    var arrays: PreparedJsonArrayPool[Self.A]
    var output: PreparedJsonParserPool
    var operations: PreparedArrayOperationPool[Self.A]
    var issues: PreparedIssueMemory
    var validation: PreparedJsonValidationPool

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.arrays.try_clone(),
            self.output.try_clone(),
            self.operations.try_clone(),
            self.issues.try_clone(),
            self.validation.try_clone(),
        )

    def into_parts(
        deinit self,
    ) -> Tuple[
        PreparedJsonArrayPool[Self.A],
        PreparedJsonParserPool,
        PreparedArrayOperationPool[Self.A],
        PreparedIssueMemory,
        PreparedJsonValidationPool,
    ]:
        return (
            self.arrays^,
            self.output^,
            self.operations^,
            self.issues^,
            self.validation^,
        )


@fieldwise_init
struct PreparedJsonArrayCodec[
    C: PreparedCodec,
    F: Movable & Deinitable = _SchemaIdentityMap,
    G: Movable & Deinitable = _SchemaIdentityClassify,
](PreparedCodec, UnsafeAuditedCapture):
    comptime A = PreparedJsonArray[Self.C.A]
    comptime Encoded = Self.C.Encoded
    comptime Error = Self.C.Error
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    comptime Inner = PreparedSequenceCodec[
        Self.C, PreparedJsonSequenceRepresentation, Self.F, Self.G
    ]
    var inner: Self.Inner

    @staticmethod
    @inline(.always)
    def audit_capture():
        Self.Inner.audit_capture()

    @staticmethod
    def new_mapped(
        var child: Self.C,
        policy: ParsePolicy,
        var resources: PreparedJsonArrayCodecResources[Self.C.A],
        var mapper: Self.F,
        var classify: Self.G,
        controls: PreparedMemory,
    ) raises SchemaIssue -> Self:
        Self.audit_capture()
        var arrays, output, operations, issues, validation = (
            resources^.into_parts()
        )
        var representation: PreparedJsonSequenceRepresentation
        try:
            representation = PreparedJsonSequenceRepresentation(
                output^, validation.try_clone()
            )
        except error:
            raise SchemaIssue.backing(error)
        var selected = PreparedSequenceCodecResources[
            Self.C.A,
            PreparedJsonSequenceCursor,
            PreparedJsonSequenceWriteAdmission,
        ](arrays^, operations^, issues^, validation^)
        return Self(
            Self.Inner.new_mapped(
                child^,
                representation^,
                policy,
                selected^,
                mapper^,
                classify^,
                controls,
            )
        )

    @staticmethod
    def new(
        var child: Self.C,
        policy: ParsePolicy,
        var resources: PreparedJsonArrayCodecResources[Self.C.A],
        controls: PreparedMemory,
    ) raises SchemaIssue -> Self where (
        Self.Error == SchemaIssue
        and Self.F == _SchemaIdentityMap
        and Self.G == _SchemaIdentityClassify
    ):
        return Self.new_mapped(
            child^,
            policy,
            resources^,
            rebind_var[Self.F](_SchemaIdentityMap()),
            rebind_var[Self.G](_SchemaIdentityClassify()),
            controls,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.inner.try_clone())

    def ast(ref self) -> ref[self] SchemaAst:
        return self.inner.ast()

    def map_schema_issue(self, var issue: SchemaIssue) -> Self.Error:
        return self.inner.map_schema_issue(issue^)

    def has_validator(self) -> Bool:
        return self.inner.has_validator()

    def has_default_validator(self) -> Bool:
        return self.inner.has_default_validator()

    def has_writer(self) -> Bool:
        return self.inner.has_writer()

    def validate_default_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises Self.Error:
        self.inner.validate_default_ref(value, context)

    def decode(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.DecodeEnv]:
        return self.inner.decode(value^, context^, construction)

    def encode(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.Encoded, Self.Error, Self.EncodeEnv]:
        return self.inner.encode(value^, context^, construction)

    def validate(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.EncodeEnv]:
        return self.inner.validate(value^, context^, construction)

    def write(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[JsonWriter, Self.Error, Self.EncodeEnv]:
        return self.inner.write(value^, writer^, construction)
