"""Owned cold binary codecs over caller-selected prepared resources."""
from .types import BinaryError
from .codec import SchemaBinary
from .bank import PreparedBinaryUnionPool, Bank
from .traversal import Traversal
from .encode import encode_payload_banked
from ...schema.prepared_codec import PreparedCodec
from ...schema.prepared_array import PreparedJsonArrayPool
from ...schema.json import JsonValue, PreparedJsonParserPool
from ...schema.ast import SchemaAst
from ...schema.context import ParseContext, ParsePolicy
from ...schema.issue import SchemaIssue
from ...core.computation import Effect, EffectConstruction
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...memory.admission import BoundedExit, BoundedFailureReason
from ..bytes import PreparedBytes, PreparedBytePool
from std.builtin.rebind import rebind_var
from ...concurrent.reference import AtomicRef
from ...core.outcome import Defect


@fieldwise_init
struct PreparedBinaryCodecResources(Movable):
    var bytes: PreparedBytePool
    var errors: PreparedJsonArrayPool[BinaryError]
    var banks: PreparedBinaryUnionPool
    var output: PreparedJsonParserPool
    var policy: ParsePolicy


@fieldwise_init
struct _Binding[C: PreparedCodec, F: def(var BinaryError) -> C.Error](
    Movable, UnsafeAuditedCapture
):
    var binary: SchemaBinary
    var codec: Self.C
    var resources: PreparedBinaryCodecResources
    var mapper: Self.F

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Closed resource fields own typed prepared inventories. Application
        # codec and mapper captures are independently audited, including refs.
        require_owned_capture[Self.C]()
        require_owned_capture[Self.F]()


def _identity[E: Movable & Deinitable](var error: BinaryError) -> E:
    comptime assert (
        E == BinaryError
    ), "identity binary mapping preserves BinaryError"
    return rebind_var[E](error^)


struct PreparedBinaryCodec[
    C: PreparedCodec,
    F: def(var BinaryError) -> C.Error = type_of(_identity[C.Error]),
](PreparedCodec, UnsafeAuditedCapture):
    comptime A = Self.C.A
    comptime Encoded = PreparedBytes
    comptime Error = Self.C.Error
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var _unsafe_binding: SharedSlot[_Binding[Self.C, Self.F]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.F]()

    def __init__(
        out self, *, var unsafe_binding: SharedSlot[_Binding[Self.C, Self.F]]
    ):
        self._unsafe_binding = unsafe_binding^

    def __init__(out self, *, deinit move: Self):
        self._unsafe_binding = move._unsafe_binding^

    def _take_binding(deinit self) -> SharedSlot[_Binding[Self.C, Self.F]]:
        return self._unsafe_binding^

    def __deinit__(deinit self):
        _ = self._unsafe_binding^

    @staticmethod
    def new_mapped(
        var binary: SchemaBinary,
        var codec: Self.C,
        var resources: PreparedBinaryCodecResources,
        var mapper: Self.F,
        storage: PreparedMemory,
    ) raises BinaryError -> Self:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "binary codec requires a managed JSON codec"
        require_owned_capture[Self.C]()
        require_owned_capture[Self.F]()
        if binary.ast().identity() != codec.ast().identity():
            raise BinaryError(BinaryError.codec_schema_mismatch)
        try:
            var binding = storage.reserve[_Binding[Self.C, Self.F]]()
            return Self(
                unsafe_binding=binding
                ^.initialize(
                    _Binding(binary^, codec^, resources^, mapper^)
                ).share()
            )
        except error:
            raise BinaryError.backing(error)

    @staticmethod
    def new(
        var binary: SchemaBinary,
        var codec: Self.C,
        var resources: PreparedBinaryCodecResources,
        storage: PreparedMemory,
    ) raises BinaryError -> PreparedBinaryCodec[
        Self.C, type_of(_identity[Self.C.Error])
    ]:
        _require_binary_root[Self.C]()
        return PreparedBinaryCodec[
            Self.C, type_of(_identity[Self.C.Error])
        ].new_mapped(
            binary^, codec^, resources^, _identity[Self.C.Error], storage
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_binding=self._unsafe_binding.try_clone())

    def ast(ref self) -> ref[self] SchemaAst:
        ref ast = self._unsafe_binding.value().binary.ast()
        # SAFETY: self owns this immutable binding and its exact AST for the
        # complete returned borrow; checked sharing never replaces that AST.
        return Pointer[SchemaAst, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=ast))
        )[]

    def map_schema_issue(self, var issue: SchemaIssue) -> Self.Error:
        return self._unsafe_binding.value().mapper(BinaryError.schema(issue^))

    def has_validator(self) -> Bool:
        return self._unsafe_binding.value().codec.has_validator()

    def has_default_validator(self) -> Bool:
        return self._unsafe_binding.value().codec.has_default_validator()

    def validate_default_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises Self.Error:
        self._unsafe_binding.value().codec.validate_default_ref(value, context)

    def decode(
        self,
        var value: PreparedBytes,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.DecodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.DecodeEnv]:
        try:
            var capture = _DecodeInput(
                self._unsafe_binding.try_clone(),
                value^,
                context^,
                construction.try_clone(),
            )
            var parsed = Effect[
                _Decoded[Self.C, Self.F], Self.Error, Self.DecodeEnv
            ].leaf_once_bounded_with_storage[
                _DecodeInput[Self.C, Self.F], 0, _decode_input[Self.C, Self.F]
            ](
                construction, capture^
            )
            return parsed^.flat_map_with_storage[
                NoneType, Self.A, _decode_value[Self.C, Self.F]
            ](construction, None)
        except error:
            return Effect[
                Self.A, Self.Error, Self.DecodeEnv
            ].construction_refused(construction, error^)

    def encode(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[PreparedBytes, Self.Error, Self.EncodeEnv]:
        try:
            var capture = _EncodeInput(
                self._unsafe_binding.try_clone(),
                value^,
                context^,
                construction.try_clone(),
            )
            var admitted = Effect[
                _Encoding[Self.C, Self.F], Self.Error, Self.EncodeEnv
            ].leaf_once_bounded_with_storage[
                _EncodeInput[Self.C, Self.F], 0, _admit_encode[Self.C, Self.F]
            ](
                construction, capture^
            )
            return admitted^.flat_map_with_storage[
                NoneType, PreparedBytes, _encode_value[Self.C, Self.F]
            ](construction, None)
        except error:
            return Effect[
                PreparedBytes, Self.Error, Self.EncodeEnv
            ].construction_refused(construction, error^)

    def validate(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.EncodeEnv],
    ) -> Effect[Self.A, Self.Error, Self.EncodeEnv]:
        return self._unsafe_binding.value().codec.validate(
            value^, context^, construction
        )


def _require_binary_root[C: PreparedCodec]():
    comptime assert (
        C.Error == BinaryError
    ), "new preserves BinaryError; use new_mapped for another root"


@fieldwise_init
struct _DecodeInput[C: PreparedCodec, F: def(var BinaryError) -> C.Error](
    Movable
):
    var owner: SharedSlot[_Binding[Self.C, Self.F]]
    var input: PreparedBytes
    var context: Optional[ParseContext]
    var construction: EffectConstruction[Self.C.Error, Self.C.DecodeEnv]

    def take_parts(
        deinit self,
    ) -> Tuple[
        SharedSlot[_Binding[Self.C, Self.F]],
        PreparedBytes,
        Optional[ParseContext],
        EffectConstruction[Self.C.Error, Self.C.DecodeEnv],
    ]:
        return (self.owner^, self.input^, self.context^, self.construction^)


@fieldwise_init
struct _Decoded[C: PreparedCodec, F: def(var BinaryError) -> C.Error](Movable):
    var owner: SharedSlot[_Binding[Self.C, Self.F]]
    var value: JsonValue
    var context: Optional[ParseContext]
    var construction: EffectConstruction[Self.C.Error, Self.C.DecodeEnv]

    def take_parts(
        deinit self,
    ) -> Tuple[
        SharedSlot[_Binding[Self.C, Self.F]],
        JsonValue,
        Optional[ParseContext],
        EffectConstruction[Self.C.Error, Self.C.DecodeEnv],
    ]:
        return (self.owner^, self.value^, self.context^, self.construction^)


def _decode_input[
    C: PreparedCodec, F: def(var BinaryError) -> C.Error
](var capture: _DecodeInput[C, F], mut environment: C.DecodeEnv) -> BoundedExit[
    _Decoded[C, F], C.Error, 0
]:
    var (owner, input, context, construction) = capture^.take_parts()
    ref binding = owner.value()
    try:
        var value = binding.binary.decode_prepared(
            input.as_span(),
            environment.memory(),
            binding.resources.output,
            binding.resources.policy,
        )
        return BoundedExit[_Decoded[C, F], C.Error, 0].success(
            _Decoded(owner^, value^, context^, construction^)
        )
    except error:
        return BoundedExit[_Decoded[C, F], C.Error, 0].failure(
            BoundedFailureReason[C.Error, 0].expected(binding.mapper(error^))
        )


def _decode_value[
    C: PreparedCodec, F: def(var BinaryError) -> C.Error
](
    unused: NoneType, var capture: _Decoded[C, F], mut environment: C.DecodeEnv
) -> Effect[C.A, C.Error, C.DecodeEnv]:
    var (owner, json, context, construction) = capture^.take_parts()
    var value = rebind_var[C.Encoded](json^)
    var result = owner.value().codec.decode(value^, context^, construction)
    _ = owner^
    return result^


@fieldwise_init
struct _EncodeInput[C: PreparedCodec, F: def(var BinaryError) -> C.Error](
    Movable
):
    var owner: SharedSlot[_Binding[Self.C, Self.F]]
    var input: Self.C.A
    var context: Optional[ParseContext]
    var construction: EffectConstruction[Self.C.Error, Self.C.EncodeEnv]

    def take_parts(
        deinit self,
    ) -> Tuple[
        SharedSlot[_Binding[Self.C, Self.F]],
        Self.C.A,
        Optional[ParseContext],
        EffectConstruction[Self.C.Error, Self.C.EncodeEnv],
    ]:
        return (self.owner^, self.input^, self.context^, self.construction^)


@fieldwise_init
struct _Encoding[C: PreparedCodec, F: def(var BinaryError) -> C.Error](Movable):
    var owner: SharedSlot[_Binding[Self.C, Self.F]]
    var input: Self.C.A
    var context: Optional[ParseContext]
    var construction: EffectConstruction[Self.C.Error, Self.C.EncodeEnv]
    var bytes: PreparedBytes
    var traversal: Traversal
    var bank: Bank

    def take_parts(
        deinit self,
    ) -> Tuple[
        SharedSlot[_Binding[Self.C, Self.F]],
        Self.C.A,
        Optional[ParseContext],
        EffectConstruction[Self.C.Error, Self.C.EncodeEnv],
        PreparedBytes,
        Traversal,
        Bank,
    ]:
        return (
            self.owner^,
            self.input^,
            self.context^,
            self.construction^,
            self.bytes^,
            self.traversal^,
            self.bank^,
        )


def _admit_encode[
    C: PreparedCodec, F: def(var BinaryError) -> C.Error
](var capture: _EncodeInput[C, F], mut environment: C.EncodeEnv) -> BoundedExit[
    _Encoding[C, F], C.Error, 0
]:
    var (owner, input, context, construction) = capture^.take_parts()
    ref binding = owner.value()
    try:
        var bytes = binding.resources.bytes.checkout()
        if not binding.binary._traversal:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        var traversal = binding.binary._traversal.value().reserve()
        var bank = binding.resources.banks.admit(binding.resources.errors)
        return BoundedExit[_Encoding[C, F], C.Error, 0].success(
            _Encoding(
                owner^,
                input^,
                context^,
                construction^,
                bytes^,
                traversal^,
                bank^,
            )
        )
    except error:
        return BoundedExit[_Encoding[C, F], C.Error, 0].failure(
            BoundedFailureReason[C.Error, 0].expected(
                binding.mapper(BinaryError.backing(error))
            )
        )


@fieldwise_init
struct _Finish[C: PreparedCodec, F: def(var BinaryError) -> C.Error](Movable):
    var owner: SharedSlot[_Binding[Self.C, Self.F]]
    var bytes: PreparedBytes
    var traversal: Traversal
    var bank: Bank
    var construction: EffectConstruction[Self.C.Error, Self.C.EncodeEnv]

    def take_parts(
        deinit self,
    ) -> Tuple[
        SharedSlot[_Binding[Self.C, Self.F]],
        PreparedBytes,
        Traversal,
        Bank,
        EffectConstruction[Self.C.Error, Self.C.EncodeEnv],
    ]:
        return (
            self.owner^,
            self.bytes^,
            self.traversal^,
            self.bank^,
            self.construction^,
        )


def _encode_value[
    C: PreparedCodec, F: def(var BinaryError) -> C.Error
](
    unused: NoneType, var capture: _Encoding[C, F], mut environment: C.EncodeEnv
) -> Effect[PreparedBytes, C.Error, C.EncodeEnv]:
    var (owner, input, context, construction, bytes, traversal, bank) = (
        capture^.take_parts()
    )
    try:
        var retained = owner.try_clone()
        var next_construction = construction.try_clone()
        var finish: Optional[_Finish[C, F]] = _Finish(
            retained^, bytes^, traversal^, bank^, next_construction^
        )
        var state: AtomicRef[Optional[_Finish[C, F]]]
        try:
            state = (
                AtomicRef[Optional[_Finish[C, F]]]
                .prepare(environment.memory(), finish^)
                .take()
            )
        except refusal:
            raise refusal.reason.copy()
        var next = _FinishHolder(state^)
        var encoded = owner.value().codec.encode(input^, context^, construction)
        _ = owner^
        return encoded^.flat_map_with_storage[
            _FinishHolder[C, F], PreparedBytes, _finish_encode[C, F]
        ](construction, next^)
    except error:
        var mapped = owner.value().mapper(BinaryError.backing(error))
        return Effect[
            PreparedBytes, C.Error, C.EncodeEnv
        ].leaf_once_bounded_with_storage[C.Error, 0, _expected_encode[C]](
            construction, mapped^
        )


def _expected_encode[
    C: PreparedCodec
](var error: C.Error, mut environment: C.EncodeEnv) -> BoundedExit[
    PreparedBytes, C.Error, 0
]:
    return BoundedExit[PreparedBytes, C.Error, 0].failure(
        BoundedFailureReason[C.Error, 0].expected(error^)
    )


@fieldwise_init
struct _FinishHolder[C: PreparedCodec, F: def(var BinaryError) -> C.Error](
    Movable, UnsafeAuditedCapture
):
    var state: AtomicRef[Optional[_Finish[Self.C, Self.F]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.F]()


def _take_finish[
    C: PreparedCodec, F: def(var BinaryError) -> C.Error
](mut value: Optional[_Finish[C, F]]) -> Optional[_Finish[C, F]]:
    if value:
        return value.take()
    return None


@fieldwise_init
struct _Write[C: PreparedCodec, F: def(var BinaryError) -> C.Error](Movable):
    var finish: _Finish[Self.C, Self.F]
    var value: JsonValue

    def take_parts(deinit self) -> Tuple[_Finish[Self.C, Self.F], JsonValue]:
        return (self.finish^, self.value^)


def _finish_encode[
    C: PreparedCodec, F: def(var BinaryError) -> C.Error
](
    capture: _FinishHolder[C, F],
    var value: C.Encoded,
    mut environment: C.EncodeEnv,
) -> Effect[PreparedBytes, C.Error, C.EncodeEnv]:
    var claimed = capture.state.modify_in_place_now(_take_finish[C, F])
    # Only the once-owned encoder success reaches this continuation. The
    # admitted lock cell transfers its physical output bundle exactly once.
    var finish = claimed.take()
    var construction: EffectConstruction[C.Error, C.EncodeEnv]
    try:
        construction = finish.construction.try_clone()
    except error:
        return Effect[PreparedBytes, C.Error, C.EncodeEnv].construction_refused(
            finish.construction, error^
        )
    var write = _Write(finish^, rebind_var[JsonValue](value^))
    return Effect[
        PreparedBytes, C.Error, C.EncodeEnv
    ].leaf_once_bounded_with_storage[_Write[C, F], 0, _write_binary[C, F]](
        construction, write^
    )


def _write_binary[
    C: PreparedCodec, F: def(var BinaryError) -> C.Error
](var capture: _Write[C, F], mut environment: C.EncodeEnv) -> BoundedExit[
    PreparedBytes, C.Error, 0
]:
    var (finish, value) = capture^.take_parts()
    var (owner, bytes, traversal, bank, _) = finish^.take_parts()
    ref binding = owner.value()
    try:
        encode_payload_banked(
            binding.binary._ast,
            value,
            binding.binary._identity,
            binding.binary._limits,
            environment.memory(),
            traversal,
            bytes,
            bank,
            binding.binary._diagnostics(),
        )
        _ = bank^
        _ = traversal^
        _ = owner^
        return BoundedExit[PreparedBytes, C.Error, 0].success(bytes^)
    except error:
        return BoundedExit[PreparedBytes, C.Error, 0].failure(
            BoundedFailureReason[C.Error, 0].expected(binding.mapper(error^))
        )
