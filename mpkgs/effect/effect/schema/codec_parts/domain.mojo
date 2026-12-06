"""Direction-specific domain mapping over the existing typed Effect graph."""
from ..effect import Codec
from ..ast import HasSchemaAst, SchemaAst
from ..issue import SchemaIssue
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError


trait DomainCodecProtocol(HasSchemaAst):
    comptime A: Movable & Deinitable
    comptime Encoded: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime DecodeEnv: HasMemory
    comptime EncodeEnv: HasMemory

    def try_clone(self) raises MemoryError -> Self:
        ...

    def decode_once(
        self,
        var value: Self.Encoded,
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.DecodeEnv]:
        ...

    def encode_once(
        self,
        var value: Self.A,
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.Encoded, Self.Error, Self.EncodeEnv]:
        ...

    def validate_once(
        self,
        var value: Self.A,
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.EncodeEnv]:
        ...


def _map[
    X: Movable & Deinitable, F: def(var SchemaIssue) -> X
](mapper: SharedSlot[F], var issue: SchemaIssue) -> X:
    return mapper.value()(issue^)


@fieldwise_init
struct DomainCodec[
    C: Codec & HasSchemaAst,
    X: Movable & Deinitable,
    DMap: def(var SchemaIssue) -> X,
    EMap: def(var SchemaIssue) -> X,
](DomainCodecProtocol):
    comptime A = Self.C.A
    comptime Encoded = Self.C.Encoded
    comptime Error = Self.X
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var codec: Self.C
    var decode_issue: SharedSlot[Self.DMap]
    var encode_issue: SharedSlot[Self.EMap]

    @staticmethod
    def from_schema(
        var codec: Self.C,
        var decode_issue: Self.DMap,
        var encode_issue: Self.EMap,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        var decode_slot = memory.reserve[Self.DMap]()
        var encode_slot = memory.reserve[Self.EMap]()
        return Self(
            codec^,
            decode_slot^.initialize(decode_issue^).share(),
            encode_slot^.initialize(encode_issue^).share(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self.codec.ast()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.codec.try_clone(),
            self.decode_issue.try_clone(),
            self.encode_issue.try_clone(),
        )

    def decode_once(
        self,
        var value: Self.Encoded,
        construction: EffectConstruction[Self.X, Self.DecodeEnv],
    ) -> Effect[Self.A, Self.X, Self.DecodeEnv]:
        try:
            var memory = construction.memory().try_clone()
            var mapper = self.decode_issue.try_clone()
            var source = self.codec.decode_once(value^, memory)
            return source^.map_error_with_storage[
                SharedSlot[Self.DMap], Self.X, _map[Self.X, Self.DMap]
            ](construction, mapper^)
        except error:
            return .construction_refused(construction, error^)

    def encode_once(
        self,
        var value: Self.A,
        construction: EffectConstruction[Self.X, Self.EncodeEnv],
    ) -> Effect[Self.Encoded, Self.X, Self.EncodeEnv]:
        try:
            var memory = construction.memory().try_clone()
            var mapper = self.encode_issue.try_clone()
            var source = self.codec.encode_once(value^, memory)
            return source^.map_error_with_storage[
                SharedSlot[Self.EMap], Self.X, _map[Self.X, Self.EMap]
            ](construction, mapper^)
        except error:
            return .construction_refused(construction, error^)

    def validate_once(
        self,
        var value: Self.A,
        construction: EffectConstruction[Self.X, Self.EncodeEnv],
    ) -> Effect[Self.A, Self.X, Self.EncodeEnv]:
        try:
            var memory = construction.memory().try_clone()
            var mapper = self.encode_issue.try_clone()
            var source = self.codec.validate_once(value^, memory)
            return source^.map_error_with_storage[
                SharedSlot[Self.EMap], Self.X, _map[Self.X, Self.EMap]
            ](construction, mapper^)
        except error:
            return .construction_refused(construction, error^)
