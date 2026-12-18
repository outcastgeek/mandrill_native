"""Heterogeneous pure descriptors with audited typed callback owners."""
from std.builtin.rebind import rebind, rebind_var
from ..codec import (
    ReusablePureCodec,
    RawPureCodec,
    UnconfiguredCodec,
    EquivalenceCodec,
)
from ..ast import HasSchemaAst, SchemaAst, SchemaShape
from ..context import ParseContext
from ..issue import SchemaIssue, SchemaIssueKind
from ..owned_writer import JsonWriter
from ...core.outcome import Outcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import SharedErasedLease, PreparedMemory, MemoryError


@fieldwise_init
struct _Validation[A: Movable & Deinitable](Movable):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.A, mut Optional[ParseContext]
    ) thin -> Outcome[NoneType, SchemaIssue]

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.invoke)


@fieldwise_init
struct _Writing[A: Movable & Deinitable](Movable):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.A, mut JsonWriter
    ) thin -> Outcome[NoneType, SchemaIssue]

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.invoke)


@fieldwise_init
struct _Equality[A: Movable & Deinitable](Movable):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.A, Self.A
    ) thin -> Bool

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.invoke)


@fieldwise_init
struct _Callbacks[D: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var decode: Self.D
    var encode: Self.E


@fieldwise_init
struct BoxedPureCodec[
    Value: Movable & Deinitable, EncodedType: Movable & Deinitable
](HasSchemaAst, RawPureCodec, UnconfiguredCodec, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime Encoded = Self.EncodedType
    var metadata: SchemaAst
    var owner: SharedErasedLease
    var decoding: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        Self.Encoded,
        mut Optional[ParseContext],
    ) thin -> Outcome[Self.A, SchemaIssue]
    var encoding: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.A, mut Optional[ParseContext]
    ) thin -> Outcome[Self.Encoded, SchemaIssue]
    var validation: Optional[_Validation[Self.A]]
    var writing: Optional[_Writing[Self.A]]
    var equality: Optional[_Equality[Self.A]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Every thin thunk is paired with its exact audited typed owner at
        # construction. No application value or borrowed context is erased.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.Encoded]()

    @staticmethod
    def from_codec[
        C: RawPureCodec & HasSchemaAst
    ](var codec: C, memory: PreparedMemory) raises MemoryError -> Self where (
        C.A == Self.A and C.Encoded == Self.Encoded
    ):
        require_owned_capture[C]()
        comptime if C == Self:
            return rebind_var[Self](codec^)
        var metadata = codec.ast().try_clone()
        var validate = codec.has_type_validator()
        var write = codec.has_writer()
        var owner = memory.reserve[C]().initialize(codec^).erase().share()
        var validation: Optional[_Validation[Self.A]] = None
        var writing: Optional[_Writing[Self.A]] = None
        var equality: Optional[_Equality[Self.A]] = None
        if validate:
            validation = _Validation[Self.A](
                owner.try_clone(), Self._validate[C]
            )
        if write:
            writing = _Writing[Self.A](owner.try_clone(), Self._write[C])
        comptime if conforms_to(C, EquivalenceCodec):
            equality = _Equality[Self.A](owner.try_clone(), Self._equal[C])
        return Self(
            metadata^,
            owner^,
            Self._decode[C],
            Self._encode[C],
            validation^,
            writing^,
            equality^,
        )

    @staticmethod
    def with_context_ast[
        D: def(Self.Encoded, mut Optional[ParseContext]) -> Outcome[
            Self.A, SchemaIssue
        ],
        E: def(Self.A, mut Optional[ParseContext]) -> Outcome[
            Self.Encoded, SchemaIssue
        ],
    ](
        var metadata: SchemaAst,
        var decode: D,
        var encode: E,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        require_owned_capture[D]()
        require_owned_capture[E]()
        var owner = (
            memory.reserve[_Callbacks[D, E]]()
            .initialize(_Callbacks[D, E](decode^, encode^))
            .erase()
            .share()
        )
        return Self(
            metadata^,
            owner^,
            Self._context_decode[D, E],
            Self._context_encode[D, E],
            None,
            None,
            None,
        )

    @staticmethod
    def with_ast[
        D: def(Self.Encoded) -> Outcome[Self.A, SchemaIssue],
        E: def(Self.A) -> Outcome[Self.Encoded, SchemaIssue],
    ](
        var metadata: SchemaAst,
        var decode: D,
        var encode: E,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        require_owned_capture[D]()
        require_owned_capture[E]()
        var owner = (
            memory.reserve[_Callbacks[D, E]]()
            .initialize(_Callbacks[D, E](decode^, encode^))
            .erase()
            .share()
        )
        return Self(
            metadata^,
            owner^,
            Self._plain_decode[D, E],
            Self._plain_encode[D, E],
            None,
            None,
            None,
        )

    @staticmethod
    def new[
        D: def(Self.Encoded) -> Outcome[Self.A, SchemaIssue],
        E: def(Self.A) -> Outcome[Self.Encoded, SchemaIssue],
    ](
        var decode: D, var encode: E, memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        var metadata = SchemaAst.new(SchemaShape.opaque(), memory)
        try:
            return Self.with_ast(metadata^, decode^, encode^, memory)
        except error:
            raise SchemaIssue.backing(error)

    @staticmethod
    def _context_decode[
        D: def(Self.Encoded, mut Optional[ParseContext]) -> Outcome[
            Self.A, SchemaIssue
        ],
        E: def(Self.A, mut Optional[ParseContext]) -> Outcome[
            Self.Encoded, SchemaIssue
        ],
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        value: Self.Encoded,
        mut context: Optional[ParseContext],
    ) -> Outcome[Self.A, SchemaIssue]:
        return pointer.unsafe_bitcast[_Callbacks[D, E]]()[].decode(
            value, context
        )

    @staticmethod
    def _context_encode[
        D: def(Self.Encoded, mut Optional[ParseContext]) -> Outcome[
            Self.A, SchemaIssue
        ],
        E: def(Self.A, mut Optional[ParseContext]) -> Outcome[
            Self.Encoded, SchemaIssue
        ],
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        value: Self.A,
        mut context: Optional[ParseContext],
    ) -> Outcome[Self.Encoded, SchemaIssue]:
        return pointer.unsafe_bitcast[_Callbacks[D, E]]()[].encode(
            value, context
        )

    @staticmethod
    def _plain_decode[
        D: def(Self.Encoded) -> Outcome[Self.A, SchemaIssue],
        E: def(Self.A) -> Outcome[Self.Encoded, SchemaIssue],
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        value: Self.Encoded,
        mut context: Optional[ParseContext],
    ) -> Outcome[Self.A, SchemaIssue]:
        return pointer.unsafe_bitcast[_Callbacks[D, E]]()[].decode(value)

    @staticmethod
    def _plain_encode[
        D: def(Self.Encoded) -> Outcome[Self.A, SchemaIssue],
        E: def(Self.A) -> Outcome[Self.Encoded, SchemaIssue],
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        value: Self.A,
        mut context: Optional[ParseContext],
    ) -> Outcome[Self.Encoded, SchemaIssue]:
        return pointer.unsafe_bitcast[_Callbacks[D, E]]()[].encode(value)

    def with_context_type_validator[
        F: def(Self.A, mut Optional[ParseContext]) -> Outcome[
            NoneType, SchemaIssue
        ]
    ](
        deinit self, var callback: F, memory: PreparedMemory
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        self.validation = _Validation[Self.A](
            memory.reserve[F]().initialize(callback^).erase().share(),
            Self._context_validation[F],
        )
        return self^

    def with_type_validator[
        F: def(Self.A) -> Outcome[NoneType, SchemaIssue]
    ](
        deinit self, var callback: F, memory: PreparedMemory
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        self.validation = _Validation[Self.A](
            memory.reserve[F]().initialize(callback^).erase().share(),
            Self._plain_validation[F],
        )
        return self^

    @staticmethod
    def _context_validation[
        F: def(Self.A, mut Optional[ParseContext]) -> Outcome[
            NoneType, SchemaIssue
        ]
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        value: Self.A,
        mut context: Optional[ParseContext],
    ) -> Outcome[NoneType, SchemaIssue]:
        return pointer.unsafe_bitcast[F]()[](value, context)

    @staticmethod
    def _plain_validation[
        F: def(Self.A) -> Outcome[NoneType, SchemaIssue]
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        value: Self.A,
        mut context: Optional[ParseContext],
    ) -> Outcome[NoneType, SchemaIssue]:
        return pointer.unsafe_bitcast[F]()[](value)

    def with_writer[
        F: def(Self.A, mut JsonWriter) -> Outcome[NoneType, SchemaIssue]
    ](
        deinit self, var callback: F, memory: PreparedMemory
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        self.writing = _Writing[Self.A](
            memory.reserve[F]().initialize(callback^).erase().share(),
            Self._callback_write[F],
        )
        return self^

    @staticmethod
    def _callback_write[
        F: def(Self.A, mut JsonWriter) -> Outcome[NoneType, SchemaIssue]
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        value: Self.A,
        mut writer: JsonWriter,
    ) -> Outcome[NoneType, SchemaIssue]:
        return pointer.unsafe_bitcast[F]()[](value, writer)

    def with_equivalence[
        F: def(Self.A, Self.A) -> Bool
    ](
        deinit self, var callback: F, memory: PreparedMemory
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        self.equality = _Equality[Self.A](
            memory.reserve[F]().initialize(callback^).erase().share(),
            Self._callback_equal[F],
        )
        return self^

    @staticmethod
    def _callback_equal[
        F: def(Self.A, Self.A) -> Bool
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin], left: Self.A, right: Self.A
    ) -> Bool:
        return pointer.unsafe_bitcast[F]()[](left, right)

    @staticmethod
    def _decode[
        C: RawPureCodec
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        value: Self.Encoded,
        mut context: Optional[ParseContext],
    ) -> Outcome[Self.A, SchemaIssue] where (
        C.A == Self.A and C.Encoded == Self.Encoded
    ):
        try:
            var decoded = pointer.unsafe_bitcast[C]()[].decode_callback_ref(
                rebind[C.Encoded](value), context
            )
            return .success(rebind_var[Self.A](decoded^))
        except issue:
            return .failure(issue^)

    @staticmethod
    def _encode[
        C: RawPureCodec
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        value: Self.A,
        mut context: Optional[ParseContext],
    ) -> Outcome[Self.Encoded, SchemaIssue] where (
        C.A == Self.A and C.Encoded == Self.Encoded
    ):
        try:
            var encoded = pointer.unsafe_bitcast[C]()[].encode_callback_ref(
                rebind[C.A](value), context
            )
            return .success(rebind_var[Self.Encoded](encoded^))
        except issue:
            return .failure(issue^)

    @staticmethod
    def _validate[
        C: RawPureCodec
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        value: Self.A,
        mut context: Optional[ParseContext],
    ) -> Outcome[NoneType, SchemaIssue] where (C.A == Self.A):
        try:
            pointer.unsafe_bitcast[C]()[].validate_callback_ref(
                rebind[C.A](value), context
            )
            return .success(None)
        except issue:
            return .failure(issue^)

    @staticmethod
    def _write[
        C: ReusablePureCodec
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        value: Self.A,
        mut writer: JsonWriter,
    ) -> Outcome[NoneType, SchemaIssue] where (C.A == Self.A):
        try:
            pointer.unsafe_bitcast[C]()[].write_raw_ref(
                rebind[C.A](value), writer
            )
            return .success(None)
        except issue:
            return .failure(issue^)

    @staticmethod
    def _equal[
        C: EquivalenceCodec
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin], left: Self.A, right: Self.A
    ) -> Bool where (C.A == Self.A):
        return pointer.unsafe_bitcast[C]()[].equivalent(
            rebind[C.A](left), rebind[C.A](right)
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self.metadata

    def try_clone(self) raises MemoryError -> Self:
        var validation: Optional[_Validation[Self.A]] = None
        var writing: Optional[_Writing[Self.A]] = None
        var equality: Optional[_Equality[Self.A]] = None
        if self.validation:
            validation = self.validation.value().try_clone()
        if self.writing:
            writing = self.writing.value().try_clone()
        if self.equality:
            equality = self.equality.value().try_clone()
        return Self(
            self.metadata.try_clone(),
            self.owner.try_clone(),
            self.decoding,
            self.encoding,
            validation^,
            writing^,
            equality^,
        )

    def decode_callback_ref(
        self, value: Self.Encoded, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        return self.decoding(self.owner._unsafe_data(), value, context).take()

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.Encoded:
        return self.encoding(self.owner._unsafe_data(), value, context).take()

    def decode_in_ref(
        self, value: Self.Encoded, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        if context:
            context.value().visit()
        return self.decode_callback_ref(value, context)

    def encode_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.Encoded:
        if context:
            context.value().visit()
        return self.encode_callback_ref(value, context)

    def decode_unconfigured(
        self, value: Self.Encoded
    ) raises SchemaIssue -> Self.A:
        var context: Optional[ParseContext] = None
        return self.decode_in_ref(value, context)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> Self.Encoded:
        var context: Optional[ParseContext] = None
        return self.encode_in_ref(value, context)

    def decode(
        self, value: Self.Encoded, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        var retained: Optional[ParseContext]
        try:
            retained = context.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        return self.decode_in_ref(value, retained)

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> Self.Encoded:
        var retained: Optional[ParseContext]
        try:
            retained = context.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        return self.encode_in_ref(value, retained)

    def has_type_validator(self) -> Bool:
        return Bool(self.validation)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if self.validation:
            _ = (
                self.validation.value()
                .invoke(
                    self.validation.value().owner._unsafe_data(), value, context
                )
                .take()
            )
            return
        raise SchemaIssue(SchemaIssueKind.missing_validator)

    def validate_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            context.value().visit()
        self.validate_callback_ref(value, context)

    def validate_ref(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        var retained: Optional[ParseContext]
        try:
            retained = context.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        self.validate_in_ref(value, retained)

    def has_writer(self) -> Bool:
        return Bool(self.writing)

    def write_raw_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        if self.writing:
            _ = (
                self.writing.value()
                .invoke(
                    self.writing.value().owner._unsafe_data(), value, writer
                )
                .take()
            )
            return
        raise SchemaIssue(SchemaIssueKind.unsupported_representation)

    def has_equivalence(self) -> Bool:
        return Bool(self.equality)

    def try_equivalent(self, left: Self.A, right: Self.A) -> Optional[Bool]:
        if self.equality:
            return self.equality.value().invoke(
                self.equality.value().owner._unsafe_data(), left, right
            )
        return None


@fieldwise_init
struct _ThinDecode[A: Movable & Deinitable, Encoded: Movable & Deinitable](
    Movable, UnsafeAuditedCapture, def(Encoded) -> Outcome[A, SchemaIssue]
):
    var callback: def(Self.Encoded) thin -> Outcome[Self.A, SchemaIssue]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # A thin program address has no captured environment or borrowed data.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.Encoded]()

    def __call__(self, value: Self.Encoded) -> Outcome[Self.A, SchemaIssue]:
        return self.callback(value)


@fieldwise_init
struct _ThinEncode[A: Movable & Deinitable, Encoded: Movable & Deinitable](
    Movable, UnsafeAuditedCapture, def(A) -> Outcome[Encoded, SchemaIssue]
):
    var callback: def(Self.A) thin -> Outcome[Self.Encoded, SchemaIssue]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.Encoded]()

    def __call__(self, value: Self.A) -> Outcome[Self.Encoded, SchemaIssue]:
        return self.callback(value)


def pure_codec[
    A: Movable & Deinitable, Encoded: Movable & Deinitable
](
    decode: def(Encoded) thin -> Outcome[A, SchemaIssue],
    encode: def(A) thin -> Outcome[Encoded, SchemaIssue],
    memory: PreparedMemory,
) raises SchemaIssue -> BoxedPureCodec[A, Encoded]:
    return BoxedPureCodec[A, Encoded].new(
        _ThinDecode[A, Encoded](decode), _ThinEncode[A, Encoded](encode), memory
    )
