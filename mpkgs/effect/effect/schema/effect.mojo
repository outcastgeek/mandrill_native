"""Cold typed codec directions using independent decode/encode environments."""
from .codec import (
    ReusablePureCodec,
    RawPureCodec,
    ValidatingCodec,
    JsonWritingCodec,
    _writer_issue,
)
from .ast import HasSchemaAst, SchemaAst
from .context import ParseContext, ParsePolicy, SchemaPolicy
from .issue import SchemaIssue, SchemaIssueKind
from .json import JsonValue
from .validation import check_prepared_json
from .owned_writer import JsonWriter
from ..encoding.bytes import PreparedBytePool
from ..core.computation import Effect, HasMemory
from ..core.outcome import Refusal
from ..memory.admission import BoundedFailureReason, BoundedExit
from ..memory.storage import PreparedMemory, MemoryError


trait HasSchema(HasMemory):
    def schema_issues(ref self) -> ref[self] PreparedBytePool:
        ...

    def schema_policy(self) -> ParsePolicy:
        ...


trait HasSchemaPolicy(HasMemory):
    """Explicit full invocation policy; legacy ParsePolicy is not promoted."""

    def schema_issues(ref self) -> ref[self] PreparedBytePool:
        ...

    def schema_full_policy(self) -> SchemaPolicy:
        ...


trait Codec(Deinitable, Movable):
    """Owned cold directions; different providers may serve D and E."""

    comptime A: Movable & Deinitable
    comptime Encoded: Movable & Deinitable
    comptime DecodeEnv: HasMemory
    comptime EncodeEnv: HasMemory

    def try_clone(self) raises MemoryError -> Self:
        ...

    def decode(
        self, var value: Self.Encoded, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        ...

    def encode(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        ...

    def decode_once(
        self, var value: Self.Encoded, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        return self.decode(value^, construction)

    def encode_once(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        return self.encode(value^, construction)

    def validate_once(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.EncodeEnv]:
        return Effect[Self.A, SchemaIssue, Self.EncodeEnv].leaf_once_bounded[
            Self.A, 0, _missing_validation[Self.A, Self.EncodeEnv], _memory
        ](value^, construction)

    def has_default_validator(self) -> Bool:
        return False

    def validate_default(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        raise SchemaIssue(SchemaIssueKind.missing_validator)


trait ContextualCodec(Codec):
    """Owned directions retaining one caller-selected traversal context."""

    def decode_in(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        ...

    def encode_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        ...

    def decode_with[
        DecodeFactory: def() raises SchemaIssue -> Self.Encoded
    ](
        self, var factory: DecodeFactory, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        return _decode_fresh(self, factory^, construction)

    def encode_with[
        EncodeFactory: def() raises SchemaIssue -> Self.A
    ](
        self, var factory: EncodeFactory, mut construction: PreparedMemory
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        return _encode_fresh(self, factory^, construction)

    def write_once(
        self,
        var value: Self.A,
        policy: JsonWriterPolicy,
        mut construction: PreparedMemory,
    ) -> Effect[EncodingBytes, SchemaIssue, Self.EncodeEnv]:
        return _write_document(self, value^, policy, construction)

    def has_validator(self) -> Bool:
        return False

    def has_writer(self) -> Bool:
        return False

    def validate_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.EncodeEnv]:
        return Effect[Self.A, SchemaIssue, Self.EncodeEnv].leaf_once_bounded[
            Tuple[Self.A, Optional[ParseContext]],
            0,
            _missing_context_validation[Self.A, Self.EncodeEnv],
            _memory,
        ]((value^, context^), construction)

    def validate_default_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            self.validate_default(value, context.value())
            return
        raise SchemaIssue(SchemaIssueKind.missing_validator)

    def write_into_once(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.EncodeEnv]:
        return Effect[JsonWriter, SchemaIssue, Self.EncodeEnv].leaf_bounded[
            NoneType, 0, _missing_writer[Self.EncodeEnv], _memory
        ](None, construction)


trait SchemaCodec(ContextualCodec, HasSchemaAst):
    """Contextual directions with actual immutable schema metadata."""

    def configured(
        self, policy: SchemaPolicy, memory: PreparedMemory
    ) raises SchemaIssue -> ConfiguredCodec[Self]:
        return ConfiguredCodec[Self].new(self, policy, memory)


trait RawCodec(SchemaCodec):
    """Genuine stored callbacks, before the public traversal boundary."""

    def decode_raw(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        ...

    def encode_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        ...

    def validate_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.EncodeEnv]:
        ...

    def write_raw(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.EncodeEnv]:
        ...


def _missing_context_validation[
    A: Movable & Deinitable, R: HasMemory
](var input: Tuple[A, Optional[ParseContext]], mut env: R) -> BoundedExit[
    A, SchemaIssue, 0
]:
    var value, context = input^
    try:
        if context:
            context.value().visit()
        raise SchemaIssue(SchemaIssueKind.missing_validator)
    except issue:
        return .failure(BoundedFailureReason[SchemaIssue, 0].expected(issue^))


def _missing_writer[
    R: HasMemory
](capture: NoneType, mut env: R) -> BoundedExit[JsonWriter, SchemaIssue, 0]:
    return .failure(
        BoundedFailureReason[SchemaIssue, 0].expected(_writer_issue())
    )


def _missing_context_writer[
    A: Movable & Deinitable, R: HasMemory
](var input: Tuple[A, JsonWriter], mut env: R) -> BoundedExit[
    JsonWriter, SchemaIssue, 0
]:
    return .failure(
        BoundedFailureReason[SchemaIssue, 0].expected(_writer_issue())
    )


@fieldwise_init
struct _Decode[C: ReusablePureCodec](Movable):
    var codec: Self.C
    var input: Self.C.Encoded


@fieldwise_init
struct _Encode[C: ReusablePureCodec](Movable):
    var codec: Self.C
    var input: Self.C.A


@fieldwise_init
struct _DecodeFactory[
    C: ReusablePureCodec, F: def() raises SchemaIssue -> C.Encoded
](Movable):
    var codec: Self.C
    var factory: Self.F


@fieldwise_init
struct _EncodeFactory[C: ReusablePureCodec, F: def() raises SchemaIssue -> C.A](
    Movable
):
    var codec: Self.C
    var factory: Self.F


def _memory(error: MemoryError) -> SchemaIssue:
    return SchemaIssue.backing(error)


def _missing_validation[
    A: Movable & Deinitable, R: HasMemory
](var value: A, mut env: R) -> BoundedExit[A, SchemaIssue, 0]:
    return BoundedExit[A, SchemaIssue, 0].failure(
        BoundedFailureReason[SchemaIssue, 0].expected(
            SchemaIssue(SchemaIssueKind.missing_validator)
        )
    )


@fieldwise_init
struct _Validation[C: ReusablePureCodec](Movable):
    var codec: Self.C
    var input: Self.C.A

    def take_parts(deinit self) -> Tuple[Self.C, Self.C.A]:
        return (self.codec^, self.input^)


def _validate[
    C: ReusablePureCodec,
    R: HasMemory,
    context_factory: def(mut R) thin raises MemoryError -> ParseContext,
](var capture: _Validation[C], mut env: R) -> BoundedExit[C.A, SchemaIssue, 0]:
    var (codec, value) = capture^.take_parts()
    if codec.has_type_validator():
        try:
            var context = context_factory(env)
            try:
                codec.validate_ref(value, context)
            except issue:
                return BoundedExit[C.A, SchemaIssue, 0].failure(_reason(issue^))
            return BoundedExit[C.A, SchemaIssue, 0].success(value^)
        except error:
            return BoundedExit[C.A, SchemaIssue, 0].failure(
                BoundedFailureReason[SchemaIssue, 0].refused(
                    Refusal(error.requested, error.available, 1, error.code)
                )
            )
    else:
        return _missing_validation[C.A, R](value^, env)


def _reason(var issue: SchemaIssue) -> BoundedFailureReason[SchemaIssue, 0]:
    if issue.kind == SchemaIssueKind.memory_refused and issue.memory:
        var memory = issue.memory.take()
        return BoundedFailureReason[SchemaIssue, 0].refused(
            Refusal(memory.requested, memory.available, 1, memory.code)
        )
    return BoundedFailureReason[SchemaIssue, 0].expected(issue^)


def _decode[
    C: ReusablePureCodec,
    R: HasMemory,
    context_factory: def(mut R) thin raises MemoryError -> ParseContext,
](var capture: _Decode[C], mut env: R,) -> BoundedExit[C.A, SchemaIssue, 0]:
    try:
        var context = context_factory(env)
        try:
            comptime if C.Encoded == JsonValue:
                # SAFETY: static equality proves the exact encoded type. This
                # cast preserves the capture's tracked immutable origin.
                var json = Pointer(to=capture.input).unsafe_bitcast[JsonValue]()
                check_prepared_json(json[], context)
            return BoundedExit[C.A, SchemaIssue, 0].success(
                capture.codec.decode(capture.input, context)
            )
        except issue:
            return BoundedExit[C.A, SchemaIssue, 0].failure(_reason(issue^))
    except error:
        return BoundedExit[C.A, SchemaIssue, 0].failure(
            BoundedFailureReason[SchemaIssue, 0].refused(
                Refusal(error.requested, error.available, 1, error.code)
            )
        )


def _encode[
    C: ReusablePureCodec,
    R: HasMemory,
    context_factory: def(mut R) thin raises MemoryError -> ParseContext,
](
    var capture: _Encode[C],
    mut env: R,
) -> BoundedExit[
    C.Encoded, SchemaIssue, 0
]:
    try:
        var context = context_factory(env)
        try:
            return BoundedExit[C.Encoded, SchemaIssue, 0].success(
                capture.codec.encode(capture.input, context)
            )
        except issue:
            return BoundedExit[C.Encoded, SchemaIssue, 0].failure(
                _reason(issue^)
            )
    except error:
        return BoundedExit[C.Encoded, SchemaIssue, 0].failure(
            BoundedFailureReason[SchemaIssue, 0].refused(
                Refusal(error.requested, error.available, 1, error.code)
            )
        )


def _decode_factory[
    C: ReusablePureCodec,
    F: def() raises SchemaIssue -> C.Encoded,
    R: HasMemory,
    context_factory: def(mut R) thin raises MemoryError -> ParseContext,
](
    capture: _DecodeFactory[C, F],
    mut env: R,
) -> BoundedExit[
    C.A, SchemaIssue, 0
]:
    var codec: C
    try:
        codec = capture.codec.try_clone()
    except error:
        return BoundedExit[C.A, SchemaIssue, 0].failure(
            BoundedFailureReason[SchemaIssue, 0].refused(
                Refusal(error.requested, error.available, 1, error.code)
            )
        )
    var input: C.Encoded
    try:
        input = capture.factory()
    except issue:
        return BoundedExit[C.A, SchemaIssue, 0].failure(_reason(issue^))
    return _decode[C, R, context_factory](_Decode(codec^, input^), env)


def _encode_factory[
    C: ReusablePureCodec,
    F: def() raises SchemaIssue -> C.A,
    R: HasMemory,
    context_factory: def(mut R) thin raises MemoryError -> ParseContext,
](
    capture: _EncodeFactory[C, F],
    mut env: R,
) -> BoundedExit[
    C.Encoded, SchemaIssue, 0
]:
    var codec: C
    try:
        codec = capture.codec.try_clone()
    except error:
        return BoundedExit[C.Encoded, SchemaIssue, 0].failure(
            BoundedFailureReason[SchemaIssue, 0].refused(
                Refusal(error.requested, error.available, 1, error.code)
            )
        )
    var input: C.A
    try:
        input = capture.factory()
    except issue:
        return BoundedExit[C.Encoded, SchemaIssue, 0].failure(_reason(issue^))
    return _encode[C, R, context_factory](_Encode(codec^, input^), env)


@fieldwise_init
struct PureEffectCodec[
    C: RawPureCodec,
    D: HasMemory,
    E: HasMemory,
    decode_context: def(mut D) thin raises MemoryError -> ParseContext,
    encode_context: def(mut E) thin raises MemoryError -> ParseContext,
    use_context_factory: Bool = True,
](
    ContextualCodec,
    HasSchemaAst where conforms_to(C, HasSchemaAst),
    RawCodec where conforms_to(C, HasSchemaAst),
):
    comptime A = Self.C.A
    comptime Encoded = Self.C.Encoded
    comptime DecodeEnv = Self.D
    comptime EncodeEnv = Self.E
    var _codec: Self.C

    def ast(
        ref self,
    ) -> ref[self] SchemaAst where conforms_to(Self.C, HasSchemaAst):
        return self._codec.ast()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._codec.try_clone())

    def decode(
        self, var value: Self.Encoded, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.D]:
        comptime if not Self.use_context_factory:
            return self.decode_in(value^, None, construction)
        var codec: Self.C
        try:
            codec = self._codec.try_clone()
        except error:
            return Effect[Self.A, SchemaIssue, Self.D].refused(error^, _memory)
        return Effect[Self.A, SchemaIssue, Self.D].leaf_once_bounded[
            _Decode[Self.C],
            0,
            _decode[Self.C, Self.D, Self.decode_context],
            _memory,
        ](_Decode(codec^, value^), construction)

    def encode(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.Encoded, SchemaIssue, Self.E]:
        comptime if not Self.use_context_factory:
            return self.encode_in(value^, None, construction)
        var codec: Self.C
        try:
            codec = self._codec.try_clone()
        except error:
            return Effect[Self.Encoded, SchemaIssue, Self.E].refused(
                error^, _memory
            )
        return Effect[Self.Encoded, SchemaIssue, Self.E].leaf_once_bounded[
            _Encode[Self.C],
            0,
            _encode[Self.C, Self.E, Self.encode_context],
            _memory,
        ](_Encode(codec^, value^), construction)

    def validate_once(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.E]:
        comptime if not Self.use_context_factory:
            return self.validate_in(value^, None, construction)
        var codec: Self.C
        try:
            codec = self._codec.try_clone()
        except error:
            return Effect[Self.A, SchemaIssue, Self.E].refused(error^, _memory)
        return Effect[Self.A, SchemaIssue, Self.E].leaf_once_bounded[
            _Validation[Self.C],
            0,
            _validate[Self.C, Self.E, Self.encode_context],
            _memory,
        ](_Validation(codec^, value^), construction)

    def has_validator(self) -> Bool:
        return self._codec.has_type_validator()

    def has_writer(self) -> Bool:
        return self._codec.has_writer()

    def decode_in(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.D]:
        try:
            var mapper = (
                construction.reserve[_IdentityIssue]()
                .initialize(_IdentityIssue())
                .share()
            )
            var input = _PreparedInput[
                Self.C, Self.Encoded, SchemaIssue, _IdentityIssue
            ](self._codec.try_clone(), value^, context^, mapper^)
            return Effect[Self.A, SchemaIssue, Self.D].leaf_once_bounded[
                _PreparedInput[
                    Self.C, Self.Encoded, SchemaIssue, _IdentityIssue
                ],
                0,
                _raw_pure_decode[Self.C, SchemaIssue, Self.D, _IdentityIssue],
                _memory,
            ](input^, construction)
        except error:
            return .refused(error^, _memory)

    def encode_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.E]:
        try:
            var mapper = (
                construction.reserve[_IdentityIssue]()
                .initialize(_IdentityIssue())
                .share()
            )
            var input = _PreparedInput[
                Self.C, Self.A, SchemaIssue, _IdentityIssue
            ](self._codec.try_clone(), value^, context^, mapper^)
            return Effect[Self.Encoded, SchemaIssue, Self.E].leaf_once_bounded[
                _PreparedInput[Self.C, Self.A, SchemaIssue, _IdentityIssue],
                0,
                _raw_pure_encode[Self.C, SchemaIssue, Self.E, _IdentityIssue],
                _memory,
            ](input^, construction)
        except error:
            return .refused(error^, _memory)

    def validate_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.E]:
        try:
            var mapper = (
                construction.reserve[_IdentityIssue]()
                .initialize(_IdentityIssue())
                .share()
            )
            var input = _PreparedInput[
                Self.C, Self.A, SchemaIssue, _IdentityIssue
            ](self._codec.try_clone(), value^, context^, mapper^)
            return Effect[Self.A, SchemaIssue, Self.E].leaf_once_bounded[
                _PreparedInput[Self.C, Self.A, SchemaIssue, _IdentityIssue],
                0,
                _pure_validate[Self.C, SchemaIssue, Self.E, _IdentityIssue],
                _memory,
            ](input^, construction)
        except error:
            return .refused(error^, _memory)

    def write_into_once(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.E]:
        if not self.has_writer():
            return Effect[JsonWriter, SchemaIssue, Self.E].leaf_bounded[
                NoneType, 0, _missing_writer[Self.E], _memory
            ](None, construction)
        try:
            var mapper = (
                construction.reserve[_IdentityIssue]()
                .initialize(_IdentityIssue())
                .share()
            )
            var input = _PureWrite[Self.C, SchemaIssue, _IdentityIssue](
                self._codec.try_clone(), value^, writer^, mapper^
            )
            return Effect[JsonWriter, SchemaIssue, Self.E].leaf_once_bounded[
                _PureWrite[Self.C, SchemaIssue, _IdentityIssue],
                0,
                _pure_write[Self.C, SchemaIssue, Self.E, _IdentityIssue],
                _memory,
            ](input^, construction)
        except error:
            return .refused(error^, _memory)

    def decode_raw(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.D]:
        try:
            var mapper = (
                construction.reserve[_IdentityIssue]()
                .initialize(_IdentityIssue())
                .share()
            )
            var input = _PreparedInput[
                Self.C, Self.Encoded, SchemaIssue, _IdentityIssue
            ](self._codec.try_clone(), value^, context^, mapper^)
            return Effect[Self.A, SchemaIssue, Self.D].leaf_once_bounded[
                _PreparedInput[
                    Self.C, Self.Encoded, SchemaIssue, _IdentityIssue
                ],
                0,
                _callback_pure_decode[
                    Self.C, SchemaIssue, Self.D, _IdentityIssue
                ],
                _memory,
            ](input^, construction)
        except error:
            return .refused(error^, _memory)

    def encode_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.E]:
        try:
            var mapper = (
                construction.reserve[_IdentityIssue]()
                .initialize(_IdentityIssue())
                .share()
            )
            var input = _PreparedInput[
                Self.C, Self.A, SchemaIssue, _IdentityIssue
            ](self._codec.try_clone(), value^, context^, mapper^)
            return Effect[Self.Encoded, SchemaIssue, Self.E].leaf_once_bounded[
                _PreparedInput[Self.C, Self.A, SchemaIssue, _IdentityIssue],
                0,
                _callback_pure_encode[
                    Self.C, SchemaIssue, Self.E, _IdentityIssue
                ],
                _memory,
            ](input^, construction)
        except error:
            return .refused(error^, _memory)

    def validate_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.E]:
        try:
            var mapper = (
                construction.reserve[_IdentityIssue]()
                .initialize(_IdentityIssue())
                .share()
            )
            var input = _PreparedInput[
                Self.C, Self.A, SchemaIssue, _IdentityIssue
            ](self._codec.try_clone(), value^, context^, mapper^)
            return Effect[Self.A, SchemaIssue, Self.E].leaf_once_bounded[
                _PreparedInput[Self.C, Self.A, SchemaIssue, _IdentityIssue],
                0,
                _callback_pure_validate[
                    Self.C, SchemaIssue, Self.E, _IdentityIssue
                ],
                _memory,
            ](input^, construction)
        except error:
            return .refused(error^, _memory)

    def write_raw(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.E]:
        try:
            var mapper = (
                construction.reserve[_IdentityIssue]()
                .initialize(_IdentityIssue())
                .share()
            )
            var input = _PureWrite[Self.C, SchemaIssue, _IdentityIssue](
                self._codec.try_clone(), value^, writer^, mapper^
            )
            return Effect[JsonWriter, SchemaIssue, Self.E].leaf_once_bounded[
                _PureWrite[Self.C, SchemaIssue, _IdentityIssue],
                0,
                _callback_pure_write[
                    Self.C, SchemaIssue, Self.E, _IdentityIssue
                ],
                _memory,
            ](input^, construction)
        except error:
            return .refused(error^, _memory)

    def validate_default_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self._codec.validate_in_ref(value, context)

    def decode_with[
        DecodeFactory: def() raises SchemaIssue -> Self.Encoded
    ](
        self, var factory: DecodeFactory, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.D]:
        var codec: Self.C
        try:
            codec = self._codec.try_clone()
        except error:
            return Effect[Self.A, SchemaIssue, Self.D].refused(error^, _memory)
        comptime if not Self.use_context_factory:
            return Effect[Self.A, SchemaIssue, Self.D].leaf_bounded[
                _DecodeFactory[Self.C, DecodeFactory],
                0,
                _decode_factory_unconfigured[Self.C, DecodeFactory, Self.D],
                _memory,
            ](_DecodeFactory(codec^, factory^), construction)
        return Effect[Self.A, SchemaIssue, Self.D].leaf_bounded[
            _DecodeFactory[Self.C, DecodeFactory],
            0,
            _decode_factory[Self.C, DecodeFactory, Self.D, Self.decode_context],
            _memory,
        ](_DecodeFactory(codec^, factory^), construction)

    def encode_with[
        EncodeFactory: def() raises SchemaIssue -> Self.A
    ](
        self, var factory: EncodeFactory, mut construction: PreparedMemory
    ) -> Effect[Self.Encoded, SchemaIssue, Self.E]:
        var codec: Self.C
        try:
            codec = self._codec.try_clone()
        except error:
            return Effect[Self.Encoded, SchemaIssue, Self.E].refused(
                error^, _memory
            )
        comptime if not Self.use_context_factory:
            return Effect[Self.Encoded, SchemaIssue, Self.E].leaf_bounded[
                _EncodeFactory[Self.C, EncodeFactory],
                0,
                _encode_factory_unconfigured[Self.C, EncodeFactory, Self.E],
                _memory,
            ](_EncodeFactory(codec^, factory^), construction)
        return Effect[Self.Encoded, SchemaIssue, Self.E].leaf_bounded[
            _EncodeFactory[Self.C, EncodeFactory],
            0,
            _encode_factory[Self.C, EncodeFactory, Self.E, Self.encode_context],
            _memory,
        ](_EncodeFactory(codec^, factory^), construction)

    def has_default_validator(self) -> Bool:
        return self._codec.has_type_validator()

    def validate_default(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        self._codec.validate_ref(value, context)


def _context[R: HasSchemaPolicy](mut env: R) raises MemoryError -> ParseContext:
    return ParseContext(env.schema_full_policy(), env.schema_issues())


def into_effect_configured[
    C: RawPureCodec, D: HasSchemaPolicy, E: HasSchemaPolicy
](var codec: C,) -> PureEffectCodec[C, D, E, _context[D], _context[E]]:
    return PureEffectCodec[C, D, E, _context[D], _context[E]](codec^)


@fieldwise_init
struct _IdentityIssue(Movable, def(var SchemaIssue) -> SchemaIssue):
    def __call__(self, var issue: SchemaIssue) -> SchemaIssue:
        return issue^


from .codec_parts.prepared_pure import (
    _Input as _PreparedInput,
    _decode as _pure_decode,
    _encode as _pure_encode,
    _validate as _pure_validate,
    _Write as _PureWrite,
    _write as _pure_write,
)


def _unconfigured_context[
    R: HasMemory
](mut env: R) raises MemoryError -> ParseContext:
    # A compile-time-disabled context factory; unconfigured directions never
    # call it or construct traversal state from an environment capability.
    raise MemoryError(MemoryError.UnsupportedRunContract)


def into_effect[
    C: RawPureCodec, D: HasMemory, E: HasMemory
](var codec: C) -> PureEffectCodec[
    C, D, E, _unconfigured_context[D], _unconfigured_context[E], False
]:
    return PureEffectCodec[
        C, D, E, _unconfigured_context[D], _unconfigured_context[E], False
    ](codec^)


def _decode_factory_unconfigured[
    C: ReusablePureCodec, F: def() raises SchemaIssue -> C.Encoded, R: HasMemory
](capture: _DecodeFactory[C, F], mut env: R) -> BoundedExit[
    C.A, SchemaIssue, 0
]:
    try:
        var value = capture.factory()
        var context: Optional[ParseContext] = None
        return .success(capture.codec.decode_in_ref(value, context))
    except issue:
        return .failure(BoundedFailureReason[SchemaIssue, 0].expected(issue^))


def _encode_factory_unconfigured[
    C: ReusablePureCodec, F: def() raises SchemaIssue -> C.A, R: HasMemory
](capture: _EncodeFactory[C, F], mut env: R) -> BoundedExit[
    C.Encoded, SchemaIssue, 0
]:
    try:
        var value = capture.factory()
        var context: Optional[ParseContext] = None
        return .success(capture.codec.encode_in_ref(value, context))
    except issue:
        return .failure(BoundedFailureReason[SchemaIssue, 0].expected(issue^))


from .codec_parts.configured import ConfiguredCodec


from .codec_parts.raw_pure_effect import (
    decode as _raw_pure_decode,
    encode as _raw_pure_encode,
)

from .codec_parts.raw_pure_effect import (
    decode_raw as _callback_pure_decode,
    encode_raw as _callback_pure_encode,
    validate_raw as _callback_pure_validate,
    write_raw as _callback_pure_write,
)

from .codec_parts.effect_io import (
    decode_with as _decode_fresh,
    encode_with as _encode_fresh,
    write_once as _write_document,
)
from .owned_writer import JsonWriterPolicy
from ..encoding.owned import EncodingBytes
