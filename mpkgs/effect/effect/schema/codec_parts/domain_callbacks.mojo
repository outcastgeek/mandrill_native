"""Three owned domain directions without schema-error reinterpretation."""
from ..ast import SchemaAst
from .domain import DomainCodecProtocol
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError


@fieldwise_init
struct _Callbacks[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    X: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
    Decode: def(var Encoded) -> Effect[A, X, D],
    Encode: def(var A) -> Effect[Encoded, X, R],
    Validate: def(var A) -> Effect[A, X, R],
](Movable, UnsafeAuditedCapture):
    var decode: Self.Decode
    var encode: Self.Encode
    var validate: Self.Validate

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Decode]()
        require_owned_capture[Self.Encode]()
        require_owned_capture[Self.Validate]()


def _owned[
    T: Movable & Deinitable, X: Movable & Deinitable, R: HasMemory
](var value: T, mut env: R) -> Exit[T, X]:
    return .success(value^)


def _decode[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    X: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
    Decode: def(var Encoded) -> Effect[A, X, D],
    Encode: def(var A) -> Effect[Encoded, X, R],
    Validate: def(var A) -> Effect[A, X, R],
](
    callbacks: SharedSlot[
        _Callbacks[A, Encoded, X, D, R, Decode, Encode, Validate]
    ],
    var value: Encoded,
    mut env: D,
) -> Effect[A, X, D]:
    return callbacks.value().decode(value^)


def _encode[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    X: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
    Decode: def(var Encoded) -> Effect[A, X, D],
    Encode: def(var A) -> Effect[Encoded, X, R],
    Validate: def(var A) -> Effect[A, X, R],
](
    callbacks: SharedSlot[
        _Callbacks[A, Encoded, X, D, R, Decode, Encode, Validate]
    ],
    var value: A,
    mut env: R,
) -> Effect[Encoded, X, R]:
    return callbacks.value().encode(value^)


def _validate[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    X: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
    Decode: def(var Encoded) -> Effect[A, X, D],
    Encode: def(var A) -> Effect[Encoded, X, R],
    Validate: def(var A) -> Effect[A, X, R],
](
    callbacks: SharedSlot[
        _Callbacks[A, Encoded, X, D, R, Decode, Encode, Validate]
    ],
    var value: A,
    mut env: R,
) -> Effect[A, X, R]:
    return callbacks.value().validate(value^)


@fieldwise_init
struct OwnedDomainCodec[
    AType: Movable & Deinitable,
    EncodedType: Movable & Deinitable,
    X: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
    Decode: def(var EncodedType) -> Effect[AType, X, D],
    Encode: def(var AType) -> Effect[EncodedType, X, R],
    Validate: def(var AType) -> Effect[AType, X, R],
](DomainCodecProtocol):
    comptime A = Self.AType
    comptime Encoded = Self.EncodedType
    comptime Error = Self.X
    comptime DecodeEnv = Self.D
    comptime EncodeEnv = Self.R
    comptime Callbacks = _Callbacks[
        Self.A,
        Self.Encoded,
        Self.X,
        Self.D,
        Self.R,
        Self.Decode,
        Self.Encode,
        Self.Validate,
    ]
    var metadata: SchemaAst
    var callbacks: SharedSlot[Self.Callbacks]

    @staticmethod
    def new(
        var metadata: SchemaAst,
        var decode: Self.Decode,
        var encode: Self.Encode,
        var validate: Self.Validate,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(
            metadata^,
            memory.reserve[Self.Callbacks]()
            .initialize(Self.Callbacks(decode^, encode^, validate^))
            .share(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self.metadata

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.metadata.try_clone(), self.callbacks.try_clone())

    def decode_once(
        self,
        var value: Self.Encoded,
        construction: EffectConstruction[Self.X, Self.D],
    ) -> Effect[Self.A, Self.X, Self.D]:
        try:
            var input = Effect[
                Self.Encoded, Self.X, Self.D
            ].leaf_once_reason_with_storage[
                Self.Encoded, _owned[Self.Encoded, Self.X, Self.D]
            ](
                construction, value^
            )
            return input^.flat_map_with_storage[
                SharedSlot[Self.Callbacks],
                Self.A,
                _decode[
                    Self.A,
                    Self.Encoded,
                    Self.X,
                    Self.D,
                    Self.R,
                    Self.Decode,
                    Self.Encode,
                    Self.Validate,
                ],
            ](construction, self.callbacks.try_clone())
        except error:
            return .construction_refused(construction, error^)

    def encode_once(
        self,
        var value: Self.A,
        construction: EffectConstruction[Self.X, Self.R],
    ) -> Effect[Self.Encoded, Self.X, Self.R]:
        try:
            var input = Effect[
                Self.A, Self.X, Self.R
            ].leaf_once_reason_with_storage[
                Self.A, _owned[Self.A, Self.X, Self.R]
            ](
                construction, value^
            )
            return input^.flat_map_with_storage[
                SharedSlot[Self.Callbacks],
                Self.Encoded,
                _encode[
                    Self.A,
                    Self.Encoded,
                    Self.X,
                    Self.D,
                    Self.R,
                    Self.Decode,
                    Self.Encode,
                    Self.Validate,
                ],
            ](construction, self.callbacks.try_clone())
        except error:
            return .construction_refused(construction, error^)

    def validate_once(
        self,
        var value: Self.A,
        construction: EffectConstruction[Self.X, Self.R],
    ) -> Effect[Self.A, Self.X, Self.R]:
        try:
            var input = Effect[
                Self.A, Self.X, Self.R
            ].leaf_once_reason_with_storage[
                Self.A, _owned[Self.A, Self.X, Self.R]
            ](
                construction, value^
            )
            return input^.flat_map_with_storage[
                SharedSlot[Self.Callbacks],
                Self.A,
                _validate[
                    Self.A,
                    Self.Encoded,
                    Self.X,
                    Self.D,
                    Self.R,
                    Self.Decode,
                    Self.Encode,
                    Self.Validate,
                ],
            ](construction, self.callbacks.try_clone())
        except error:
            return .construction_refused(construction, error^)
