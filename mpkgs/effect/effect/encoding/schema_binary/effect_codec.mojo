"""Ordinary cold binary directions with growing R-backed JSON and bytes."""
from .codec import SchemaBinary
from .types import BinaryError
from ...schema.effect import Codec
from ...schema.ast import HasSchemaAst, SchemaAst
from ...schema.json import JsonValue
from ...schema.issue import SchemaIssue
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...memory.admission import BoundedExit, BoundedFailureReason
from ..owned import EncodingBytes
from std.builtin.rebind import rebind_var


def _capacity(error: MemoryError) -> BinaryError:
    return BinaryError.backing(error)


def _issue(var issue: SchemaIssue) -> BinaryError:
    return BinaryError.schema(issue^)


@fieldwise_init
struct _Binding[C: Codec & HasSchemaAst](Movable, UnsafeAuditedCapture):
    var binary: SchemaBinary
    var codec: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Binary metadata is a closed owner family; inspect the caller codec.
        require_owned_capture[Self.C]()


struct BinaryEffectCodec[C: Codec & HasSchemaAst](
    HasSchemaAst, UnsafeAuditedCapture
):
    comptime A = Self.C.A
    comptime Encoded = EncodingBytes
    comptime Error = BinaryError
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var _unsafe_binding: SharedSlot[_Binding[Self.C]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()

    def __init__(out self, *, var unsafe_binding: SharedSlot[_Binding[Self.C]]):
        self._unsafe_binding = unsafe_binding^

    @staticmethod
    def new(
        var binary: SchemaBinary, var codec: Self.C, memory: PreparedMemory
    ) raises BinaryError -> Self:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "binary effect codec requires a JSON representation"
        require_owned_capture[Self.C]()
        if binary.ast().identity() != codec.ast().identity():
            raise BinaryError(BinaryError.codec_schema_mismatch)
        try:
            return Self(
                unsafe_binding=memory.reserve[_Binding[Self.C]]()
                .initialize(_Binding(binary^, codec^))
                .share()
            )
        except error:
            raise BinaryError.backing(error)

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_binding=self._unsafe_binding.try_clone())

    def ast(ref self) -> ref[self] SchemaAst:
        ref ast = self._unsafe_binding.value().binary.ast()
        # SAFETY: this owner retains the immutable exact binding and AST for
        # the entire borrow. Safe methods never replace a published binding.
        return Pointer[SchemaAst, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=ast))
        )[]

    def decode_once(
        self, var value: EncodingBytes, mut memory: PreparedMemory
    ) -> Effect[Self.A, BinaryError, Self.DecodeEnv]:
        var construction: EffectConstruction[BinaryError, Self.DecodeEnv]
        try:
            construction = EffectConstruction[
                BinaryError, Self.DecodeEnv
            ].from_pool(memory, _capacity)
            var input = _Start[Self.C, EncodingBytes, Self.DecodeEnv](
                self._unsafe_binding.try_clone(),
                value^,
                construction.try_clone(),
            )
            var parsed = Effect[
                _Start[Self.C, JsonValue, Self.DecodeEnv],
                BinaryError,
                Self.DecodeEnv,
            ].leaf_once_bounded_with_storage[
                _Start[Self.C, EncodingBytes, Self.DecodeEnv], 0, _parse[Self.C]
            ](
                construction, input^
            )
            return parsed^.flat_map_with_storage[
                NoneType, Self.A, _decode[Self.C]
            ](construction, None)
        except error:
            return Effect[Self.A, BinaryError, Self.DecodeEnv].refused(
                error^, _capacity
            )

    def encode_once(
        self, var value: Self.A, mut memory: PreparedMemory
    ) -> Effect[EncodingBytes, BinaryError, Self.EncodeEnv]:
        return self._input[EncodingBytes, _encode[Self.C]](value^, memory)

    def validate_once(
        self, var value: Self.A, mut memory: PreparedMemory
    ) -> Effect[Self.A, BinaryError, Self.EncodeEnv]:
        return self._input[Self.A, _validate[Self.C]](value^, memory)

    def _input[
        B: Movable & Deinitable,
        next: def(
            NoneType,
            var _Start[Self.C, Self.A, Self.EncodeEnv],
            mut Self.EncodeEnv,
        ) thin -> Effect[B, BinaryError, Self.EncodeEnv],
    ](self, var value: Self.A, mut memory: PreparedMemory) -> Effect[
        B, BinaryError, Self.EncodeEnv
    ]:
        var construction: EffectConstruction[BinaryError, Self.EncodeEnv]
        try:
            construction = EffectConstruction[
                BinaryError, Self.EncodeEnv
            ].from_pool(memory, _capacity)
            var input = _Start[Self.C, Self.A, Self.EncodeEnv](
                self._unsafe_binding.try_clone(),
                value^,
                construction.try_clone(),
            )
            var admitted = Effect[
                _Start[Self.C, Self.A, Self.EncodeEnv],
                BinaryError,
                Self.EncodeEnv,
            ].leaf_once_bounded_with_storage[
                _Start[Self.C, Self.A, Self.EncodeEnv], 0, _retain[Self.C]
            ](
                construction, input^
            )
            return admitted^.flat_map_with_storage[NoneType, B, next](
                construction, None
            )
        except error:
            return Effect[B, BinaryError, Self.EncodeEnv].refused(
                error^, _capacity
            )


@fieldwise_init
struct _Start[C: Codec & HasSchemaAst, T: Movable & Deinitable, R: HasMemory](
    Movable
):
    var owner: SharedSlot[_Binding[Self.C]]
    var value: Self.T
    var construction: EffectConstruction[BinaryError, Self.R]

    def take_parts(
        deinit self,
    ) -> Tuple[
        SharedSlot[_Binding[Self.C]],
        Self.T,
        EffectConstruction[BinaryError, Self.R],
    ]:
        return (self.owner^, self.value^, self.construction^)


def _parse[
    C: Codec & HasSchemaAst
](
    var input: _Start[C, EncodingBytes, C.DecodeEnv],
    mut environment: C.DecodeEnv,
) -> BoundedExit[_Start[C, JsonValue, C.DecodeEnv], BinaryError, 0]:
    var (owner, bytes, construction) = input^.take_parts()
    try:
        var value = owner.value().binary.decode_json(
            bytes.as_slice(), environment.memory()
        )
        return BoundedExit[
            _Start[C, JsonValue, C.DecodeEnv], BinaryError, 0
        ].success(_Start(owner^, value^, construction^))
    except error:
        return BoundedExit[
            _Start[C, JsonValue, C.DecodeEnv], BinaryError, 0
        ].failure(BoundedFailureReason[BinaryError, 0].expected(error^))


def _decode[
    C: Codec & HasSchemaAst
](
    unused: NoneType,
    var input: _Start[C, JsonValue, C.DecodeEnv],
    mut environment: C.DecodeEnv,
) -> Effect[C.A, BinaryError, C.DecodeEnv]:
    var (owner, value, construction) = input^.take_parts()
    var memory: PreparedMemory
    try:
        memory = construction.memory().try_clone()
    except error:
        return Effect[C.A, BinaryError, C.DecodeEnv].construction_refused(
            construction, error^
        )
    var exact = rebind_var[C.Encoded](value^)
    var child = owner.value().codec.decode_once(exact^, memory)
    _ = owner^
    # Ordinary mapping admits the actual full cleanup chain at runtime. Do not
    # select the prepared finite-bound mapper for an arbitrary wrapped codec.
    return child^.map_error[BinaryError, _issue, _capacity](memory)


def _retain[
    C: Codec & HasSchemaAst
](
    var input: _Start[C, C.A, C.EncodeEnv], mut environment: C.EncodeEnv
) -> BoundedExit[_Start[C, C.A, C.EncodeEnv], BinaryError, 0]:
    return BoundedExit[_Start[C, C.A, C.EncodeEnv], BinaryError, 0].success(
        input^
    )


@fieldwise_init
struct _Selected[C: Codec & HasSchemaAst](Movable):
    var owner: SharedSlot[_Binding[Self.C]]
    var construction: EffectConstruction[BinaryError, Self.C.EncodeEnv]


def _encode[
    C: Codec & HasSchemaAst
](
    unused: NoneType,
    var input: _Start[C, C.A, C.EncodeEnv],
    mut environment: C.EncodeEnv,
) -> Effect[EncodingBytes, BinaryError, C.EncodeEnv]:
    var (owner, value, construction) = input^.take_parts()
    var memory: PreparedMemory
    var retained: EffectConstruction[BinaryError, C.EncodeEnv]
    try:
        memory = construction.memory().try_clone()
        retained = construction.try_clone()
    except error:
        return Effect[
            EncodingBytes, BinaryError, C.EncodeEnv
        ].construction_refused(construction, error^)
    var child = owner.value().codec.encode_once(value^, memory)
    var mapped = child^.map_error[BinaryError, _issue, _capacity](memory)
    var selected = _Selected(owner^, retained^)
    return mapped^.flat_map_with_storage[_Selected[C], EncodingBytes, _emit[C]](
        construction, selected^
    )


def _emit[
    C: Codec & HasSchemaAst
](
    selected: _Selected[C], var input: C.Encoded, mut environment: C.EncodeEnv
) -> Effect[EncodingBytes, BinaryError, C.EncodeEnv]:
    try:
        var value = rebind_var[JsonValue](input^)
        var capture = _Start[C, JsonValue, C.EncodeEnv](
            selected.owner.try_clone(),
            value^,
            selected.construction.try_clone(),
        )
        return Effect[
            EncodingBytes, BinaryError, C.EncodeEnv
        ].leaf_once_bounded_with_storage[
            _Start[C, JsonValue, C.EncodeEnv], 0, _write[C]
        ](
            selected.construction, capture^
        )
    except error:
        return Effect[
            EncodingBytes, BinaryError, C.EncodeEnv
        ].construction_refused(selected.construction, error^)


def _write[
    C: Codec & HasSchemaAst
](
    var input: _Start[C, JsonValue, C.EncodeEnv], mut environment: C.EncodeEnv
) -> BoundedExit[EncodingBytes, BinaryError, 0]:
    var (owner, value, _) = input^.take_parts()
    try:
        var bytes = owner.value().binary.encode_json(
            value, environment.memory()
        )
        _ = owner^
        return BoundedExit[EncodingBytes, BinaryError, 0].success(bytes^)
    except error:
        return BoundedExit[EncodingBytes, BinaryError, 0].failure(
            BoundedFailureReason[BinaryError, 0].expected(error^)
        )


def _validate[
    C: Codec & HasSchemaAst
](
    unused: NoneType,
    var input: _Start[C, C.A, C.EncodeEnv],
    mut environment: C.EncodeEnv,
) -> Effect[C.A, BinaryError, C.EncodeEnv]:
    var (owner, value, construction) = input^.take_parts()
    var memory: PreparedMemory
    try:
        memory = construction.memory().try_clone()
    except error:
        return Effect[C.A, BinaryError, C.EncodeEnv].construction_refused(
            construction, error^
        )
    var child = owner.value().codec.validate_once(value^, memory)
    _ = owner^
    return child^.map_error[BinaryError, _issue, _capacity](memory)
