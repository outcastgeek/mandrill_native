"""Domain optional/nullable directions preserve absence and owned error channels."""
from .domain import DomainCodecProtocol
from ..ast import SchemaAst
from ...core.computation import Effect, EffectConstruction, HasMemory, Exit
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError


def _opaque(memory: PreparedMemory) raises MemoryError -> SchemaAst:
    try:
        return SchemaAst.opaque(memory)
    except issue:
        if issue.memory:
            raise issue.memory.take()
        raise MemoryError(MemoryError.InvalidLayout)


def _owned[
    T: Movable & Deinitable, X: Movable & Deinitable, R: HasMemory
](var value: T, mut env: R) -> Exit[T, X]:
    return .success(value^)


def _some[
    T: Movable & Deinitable
](capture: NoneType, var value: T) -> Optional[T]:
    return Optional(value^)


@fieldwise_init
struct _Plan[C: DomainCodecProtocol, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var codec: Self.C
    var construction: EffectConstruction[Self.C.Error, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()


def _decode[
    C: DomainCodecProtocol
](
    plan: _Plan[C, C.DecodeEnv],
    var input: Optional[C.Encoded],
    mut env: C.DecodeEnv,
) -> Effect[Optional[C.A], C.Error, C.DecodeEnv]:
    comptime Result = Effect[Optional[C.A], C.Error, C.DecodeEnv]
    if not input:
        return Result.from_exit_once_with_storage(
            plan.construction, .success(None)
        )
    var child = plan.codec.decode_once(input.take(), plan.construction)
    return child^.map_with_storage[NoneType, Optional[C.A], _some[C.A]](
        plan.construction, None
    )


def _encode[
    C: DomainCodecProtocol
](
    plan: _Plan[C, C.EncodeEnv], var input: Optional[C.A], mut env: C.EncodeEnv
) -> Effect[Optional[C.Encoded], C.Error, C.EncodeEnv]:
    comptime Result = Effect[Optional[C.Encoded], C.Error, C.EncodeEnv]
    if not input:
        return Result.from_exit_once_with_storage(
            plan.construction, .success(None)
        )
    var child = plan.codec.encode_once(input.take(), plan.construction)
    return child^.map_with_storage[
        NoneType, Optional[C.Encoded], _some[C.Encoded]
    ](plan.construction, None)


def _validate[
    C: DomainCodecProtocol
](
    plan: _Plan[C, C.EncodeEnv], var input: Optional[C.A], mut env: C.EncodeEnv
) -> Effect[Optional[C.A], C.Error, C.EncodeEnv]:
    comptime Result = Effect[Optional[C.A], C.Error, C.EncodeEnv]
    if not input:
        return Result.from_exit_once_with_storage(
            plan.construction, .success(None)
        )
    var child = plan.codec.validate_once(input.take(), plan.construction)
    return child^.map_with_storage[NoneType, Optional[C.A], _some[C.A]](
        plan.construction, None
    )


@fieldwise_init
struct DomainOptionalCodec[C: DomainCodecProtocol](
    DomainCodecProtocol, UnsafeAuditedCapture
):
    comptime A = Optional[Self.C.A]
    comptime Encoded = Optional[Self.C.Encoded]
    comptime Error = Self.C.Error
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var codec: Self.C
    var metadata: SchemaAst

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()

    @staticmethod
    def new(
        var codec: Self.C, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(codec^, _opaque(memory))

    def ast(ref self) -> ref[self] SchemaAst:
        return self.metadata

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.codec.try_clone(), self.metadata.try_clone())

    def decode_once(
        self,
        var value: Self.Encoded,
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.DecodeEnv]:
        comptime Input = Effect[Self.Encoded, Self.Error, Self.DecodeEnv]
        try:
            var plan = _Plan[Self.C, Self.DecodeEnv](
                self.codec.try_clone(), construction.try_clone()
            )
            var input = Input.leaf_once_reason_with_storage[
                Self.Encoded, _owned[Self.Encoded, Self.Error, Self.DecodeEnv]
            ](construction, value^)
            return input^.flat_map_with_storage[
                _Plan[Self.C, Self.DecodeEnv], Self.A, _decode[Self.C]
            ](construction, plan^)
        except error:
            return .construction_refused(construction, error^)

    def encode_once(
        self,
        var value: Self.A,
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.Encoded, Self.Error, Self.EncodeEnv]:
        comptime Input = Effect[Self.A, Self.Error, Self.EncodeEnv]
        try:
            var plan = _Plan[Self.C, Self.EncodeEnv](
                self.codec.try_clone(), construction.try_clone()
            )
            var input = Input.leaf_once_reason_with_storage[
                Self.A, _owned[Self.A, Self.Error, Self.EncodeEnv]
            ](construction, value^)
            return input^.flat_map_with_storage[
                _Plan[Self.C, Self.EncodeEnv], Self.Encoded, _encode[Self.C]
            ](construction, plan^)
        except error:
            return .construction_refused(construction, error^)

    def validate_once(
        self,
        var value: Self.A,
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.EncodeEnv]:
        comptime Input = Effect[Self.A, Self.Error, Self.EncodeEnv]
        try:
            var plan = _Plan[Self.C, Self.EncodeEnv](
                self.codec.try_clone(), construction.try_clone()
            )
            var input = Input.leaf_once_reason_with_storage[
                Self.A, _owned[Self.A, Self.Error, Self.EncodeEnv]
            ](construction, value^)
            return input^.flat_map_with_storage[
                _Plan[Self.C, Self.EncodeEnv], Self.A, _validate[Self.C]
            ](construction, plan^)
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct _NullableDecode[C: DomainCodecProtocol, P: def(C.Encoded) -> Bool](
    Movable, UnsafeAuditedCapture
):
    var codec: Self.C
    var predicate: SharedSlot[Self.P]
    var construction: EffectConstruction[Self.C.Error, Self.C.DecodeEnv]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.P]()


@fieldwise_init
struct _NullableEncode[C: DomainCodecProtocol, N: def() -> C.Encoded](
    Movable, UnsafeAuditedCapture
):
    var codec: Self.C
    var null: SharedSlot[Self.N]
    var construction: EffectConstruction[Self.C.Error, Self.C.EncodeEnv]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.N]()


def _nullable_decode[
    C: DomainCodecProtocol, P: def(C.Encoded) -> Bool
](
    plan: _NullableDecode[C, P], var input: C.Encoded, mut env: C.DecodeEnv
) -> Effect[Optional[C.A], C.Error, C.DecodeEnv]:
    comptime Result = Effect[Optional[C.A], C.Error, C.DecodeEnv]
    if plan.predicate.value()(input):
        return Result.from_exit_once_with_storage(
            plan.construction, .success(None)
        )
    var child = plan.codec.decode_once(input^, plan.construction)
    return child^.map_with_storage[NoneType, Optional[C.A], _some[C.A]](
        plan.construction, None
    )


def _produce_null[
    C: DomainCodecProtocol, N: def() -> C.Encoded
](var factory: SharedSlot[N], mut env: C.EncodeEnv) -> Exit[C.Encoded, C.Error]:
    return .success(factory.value()())


def _nullable_encode[
    C: DomainCodecProtocol, N: def() -> C.Encoded
](
    plan: _NullableEncode[C, N], var input: Optional[C.A], mut env: C.EncodeEnv
) -> Effect[C.Encoded, C.Error, C.EncodeEnv]:
    if input:
        return plan.codec.encode_once(input.take(), plan.construction)
    try:
        return Effect[
            C.Encoded, C.Error, C.EncodeEnv
        ].leaf_once_reason_with_storage[SharedSlot[N], _produce_null[C, N]](
            plan.construction, plan.null.try_clone()
        )
    except error:
        return .construction_refused(plan.construction, error^)


@fieldwise_init
struct DomainNullableCodec[
    C: DomainCodecProtocol, P: def(C.Encoded) -> Bool, N: def() -> C.Encoded
](DomainCodecProtocol, UnsafeAuditedCapture):
    comptime A = Optional[Self.C.A]
    comptime Encoded = Self.C.Encoded
    comptime Error = Self.C.Error
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var codec: Self.C
    var predicate: SharedSlot[Self.P]
    var null: SharedSlot[Self.N]
    var metadata: SchemaAst

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.P]()
        require_owned_capture[Self.N]()

    @staticmethod
    def new(
        var codec: Self.C,
        var predicate: Self.P,
        var null: Self.N,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        var metadata = _opaque(memory)
        var predicate_slot = memory.reserve[Self.P]()
        var null_slot = memory.reserve[Self.N]()
        return Self(
            codec^,
            predicate_slot^.initialize(predicate^).share(),
            null_slot^.initialize(null^).share(),
            metadata^,
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self.metadata

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.codec.try_clone(),
            self.predicate.try_clone(),
            self.null.try_clone(),
            self.metadata.try_clone(),
        )

    def decode_once(
        self,
        var value: Self.Encoded,
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.DecodeEnv]:
        try:
            var plan = _NullableDecode[Self.C, Self.P](
                self.codec.try_clone(),
                self.predicate.try_clone(),
                construction.try_clone(),
            )
            var input = Effect[
                Self.Encoded, Self.Error, Self.DecodeEnv
            ].leaf_once_reason_with_storage[
                Self.Encoded, _owned[Self.Encoded, Self.Error, Self.DecodeEnv]
            ](
                construction, value^
            )
            return input^.flat_map_with_storage[
                _NullableDecode[Self.C, Self.P],
                Self.A,
                _nullable_decode[Self.C, Self.P],
            ](construction, plan^)
        except error:
            return .construction_refused(construction, error^)

    def encode_once(
        self,
        var value: Self.A,
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.Encoded, Self.Error, Self.EncodeEnv]:
        try:
            var plan = _NullableEncode[Self.C, Self.N](
                self.codec.try_clone(),
                self.null.try_clone(),
                construction.try_clone(),
            )
            var input = Effect[
                Self.A, Self.Error, Self.EncodeEnv
            ].leaf_once_reason_with_storage[
                Self.A, _owned[Self.A, Self.Error, Self.EncodeEnv]
            ](
                construction, value^
            )
            return input^.flat_map_with_storage[
                _NullableEncode[Self.C, Self.N],
                Self.Encoded,
                _nullable_encode[Self.C, Self.N],
            ](construction, plan^)
        except error:
            return .construction_refused(construction, error^)

    def validate_once(
        self,
        var value: Self.A,
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.EncodeEnv]:
        try:
            var plan = _Plan[Self.C, Self.EncodeEnv](
                self.codec.try_clone(), construction.try_clone()
            )
            var input = Effect[
                Self.A, Self.Error, Self.EncodeEnv
            ].leaf_once_reason_with_storage[
                Self.A, _owned[Self.A, Self.Error, Self.EncodeEnv]
            ](
                construction, value^
            )
            return input^.flat_map_with_storage[
                _Plan[Self.C, Self.EncodeEnv], Self.A, _validate[Self.C]
            ](construction, plan^)
        except error:
            return .construction_refused(construction, error^)


def domain_optional[
    C: DomainCodecProtocol
](
    var codec: C, memory: PreparedMemory
) raises MemoryError -> DomainOptionalCodec[C]:
    return DomainOptionalCodec[C].new(codec^, memory)


def domain_nullable[
    C: DomainCodecProtocol, P: def(C.Encoded) -> Bool, N: def() -> C.Encoded
](
    var codec: C, var is_null: P, var null: N, memory: PreparedMemory
) raises MemoryError -> DomainNullableCodec[C, P, N]:
    return DomainNullableCodec[C, P, N].new(codec^, is_null^, null^, memory)
