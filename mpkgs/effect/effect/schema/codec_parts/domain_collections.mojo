"""Owned domain collections share the canonical ordinary collection graph."""
from .domain import DomainCodecProtocol
from ..collections.element import CollectionElement
from ..native_collections import (
    _Data,
    _Family,
    _Sequence,
    _Object,
    build_collection,
)
from ..native import (
    OrdinaryRepresentation,
    OrdinarySequenceRepresentation,
    OrdinaryObjectRepresentation,
)
from ..ast import SchemaAst, SchemaShape
from ..context import (
    ParseContext,
    ParsePolicy,
    ParseLimits,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from ..issue import SchemaIssue
from ...core.computation import Effect, EffectConstruction
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


@fieldwise_init
struct _DomainElement[
    C: DomainCodecProtocol,
    DMap: def(var SchemaIssue) -> C.Error,
    EMap: def(var SchemaIssue) -> C.Error,
](CollectionElement, UnsafeAuditedCapture):
    comptime schema = False
    comptime A = Self.C.A
    comptime Encoded = Self.C.Encoded
    comptime Error = Self.C.Error
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var codec: Self.C
    var decode_issue: SharedSlot[Self.DMap]
    var encode_issue: SharedSlot[Self.EMap]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.DMap]()
        require_owned_capture[Self.EMap]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.codec.try_clone(),
            self.decode_issue.try_clone(),
            self.encode_issue.try_clone(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self.codec.ast()

    def map_schema_issue(self, var issue: SchemaIssue) -> Self.Error:
        return self.encode_issue.value()(issue^)

    def map_decode_issue(self, var issue: SchemaIssue) -> Self.Error:
        return self.decode_issue.value()(issue^)

    def map_encode_issue(self, var issue: SchemaIssue) -> Self.Error:
        return self.encode_issue.value()(issue^)

    def has_validator(self) -> Bool:
        return True

    def decode(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.DecodeEnv]:
        return self.codec.decode_once(value^, construction)

    def encode(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.Encoded, Self.Error, Self.EncodeEnv]:
        return self.codec.encode_once(value^, construction)

    def validate(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.EncodeEnv]:
        return self.codec.validate_once(value^, construction)


@fieldwise_init
struct DomainCollectionCodec[
    C: DomainCodecProtocol,
    R: OrdinaryRepresentation,
    F: _Family,
    DMap: def(var SchemaIssue) -> C.Error,
    EMap: def(var SchemaIssue) -> C.Error,
](DomainCodecProtocol, UnsafeAuditedCapture):
    comptime Element = _DomainElement[Self.C, Self.DMap, Self.EMap]
    comptime A = Self.F.Rows[Self.C.A]
    comptime Encoded = Self.C.Encoded
    comptime Error = Self.C.Error
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var owner: SharedSlot[_Data[Self.Element, Self.R, Self.F]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        Self.Element.audit_capture()

    @staticmethod
    def new(
        var codec: Self.C,
        var representation: Self.R,
        limits: ParseLimits,
        var decode_issue: Self.DMap,
        var encode_issue: Self.EMap,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self:
        comptime assert (
            Self.C.Encoded == Self.R.Encoded
        ), "domain collection encoded roles must agree"
        var ast: SchemaAst
        comptime if Self.F.object:
            ast = SchemaAst.opaque(memory)
        else:
            var child: SchemaAst
            try:
                child = codec.ast().try_clone()
            except error:
                raise SchemaIssue.backing(error)
            ast = SchemaAst.new(
                SchemaShape.sequence(child^, limits.collection, memory), memory
            )
        try:
            var decode = memory.reserve[Self.DMap]()
            var encode = memory.reserve[Self.EMap]()
            var element = Self.Element(
                codec^,
                decode^.initialize(decode_issue^).share(),
                encode^.initialize(encode_issue^).share(),
            )
            var policy = ParsePolicy(
                limits,
                SchemaErrorMode.first(),
                UnknownFields.ignore(),
                DuplicateFields.reject(),
            )
            return Self(
                memory.reserve[_Data[Self.Element, Self.R, Self.F]]()
                .initialize(
                    _Data[Self.Element, Self.R, Self.F](
                        element^, representation^, policy, ast^
                    )
                )
                .share()
            )
        except error:
            raise SchemaIssue.backing(error)

    def ast(ref self) -> ref[self] SchemaAst:
        return Pointer[SchemaAst, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.owner.value().ast))
        )[]

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone())

    def decode_once(
        self,
        var value: Self.Encoded,
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.DecodeEnv]:
        return build_collection[
            Self.Element, Self.R, Self.F, Self.DecodeEnv, Self.A, 0
        ](self.owner, value^, None, None, None, construction)

    def encode_once(
        self,
        var value: Self.A,
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.Encoded, Self.Error, Self.EncodeEnv]:
        return build_collection[
            Self.Element, Self.R, Self.F, Self.EncodeEnv, Self.Encoded, 1
        ](self.owner, None, value^, None, None, construction)

    def validate_once(
        self,
        var value: Self.A,
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.EncodeEnv]:
        return build_collection[
            Self.Element, Self.R, Self.F, Self.EncodeEnv, Self.A, 2
        ](self.owner, None, value^, None, None, construction)


def domain_sequence[
    C: DomainCodecProtocol,
    R: OrdinarySequenceRepresentation,
    DMap: def(var SchemaIssue) -> C.Error,
    EMap: def(var SchemaIssue) -> C.Error,
](
    var codec: C,
    var representation: R,
    limits: ParseLimits,
    var decode_issue: DMap,
    var encode_issue: EMap,
    memory: PreparedMemory,
) raises SchemaIssue -> DomainCollectionCodec[C, R, _Sequence, DMap, EMap]:
    return DomainCollectionCodec[C, R, _Sequence, DMap, EMap].new(
        codec^, representation^, limits, decode_issue^, encode_issue^, memory
    )


def domain_map[
    C: DomainCodecProtocol,
    R: OrdinaryObjectRepresentation,
    DMap: def(var SchemaIssue) -> C.Error,
    EMap: def(var SchemaIssue) -> C.Error,
](
    var codec: C,
    var representation: R,
    limits: ParseLimits,
    var decode_issue: DMap,
    var encode_issue: EMap,
    memory: PreparedMemory,
) raises SchemaIssue -> DomainCollectionCodec[C, R, _Object, DMap, EMap]:
    return DomainCollectionCodec[C, R, _Object, DMap, EMap].new(
        codec^, representation^, limits, decode_issue^, encode_issue^, memory
    )
