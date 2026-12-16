"""Owned contextual callbacks described by the existing Effect graph."""
from ..effect import (
    Codec,
    ContextualCodec,
    RawCodec,
    _memory,
    _missing_context_validation,
    _missing_context_writer,
    _missing_writer,
)
from ..owned_writer import JsonWriter, WriterBoundary
from .witnesses import OwnedValidation, OwnedWriter, BorrowedDefault
from ..ast import HasSchemaAst, SchemaAst
from ..context import ParseContext
from ..issue import SchemaIssue, SchemaIssueKind
from ..json import JsonValue
from ..validation import check_prepared_json
from ...core.computation import Effect, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import Outcome, FailureReason
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...memory.admission import BoundedExit, BoundedFailureReason


@fieldwise_init
struct _Directions[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
    Decode: def(var Encoded, var Optional[ParseContext]) -> Effect[
        A, SchemaIssue, D
    ],
    Encode: def(var A, var Optional[ParseContext]) -> Effect[
        Encoded, SchemaIssue, R
    ],
](Movable, UnsafeAuditedCapture):
    var decode: Self.Decode
    var encode: Self.Encode

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Decode]()
        require_owned_capture[Self.Encode]()


@fieldwise_init
struct _OwnedInput[T: Movable & Deinitable](Movable):
    var value: Self.T
    var context: Optional[ParseContext]

    def unpack(deinit self) -> Tuple[Self.T, Optional[ParseContext]]:
        return self.value^, self.context^


def _check_representation[
    T: Movable & Deinitable
](value: T, mut context: ParseContext) raises SchemaIssue:
    comptime if T == JsonValue:
        var json = Pointer(to=value).unsafe_bitcast[JsonValue]()
        check_prepared_json(json[], context)


def _admit_decode[
    T: Movable & Deinitable, R: HasMemory
](var input: _OwnedInput[T], mut env: R) -> BoundedExit[
    _OwnedInput[T], SchemaIssue, 0
]:
    try:
        if input.context:
            input.context.value().visit()
            _check_representation(input.value, input.context.value())
        return .success(input^)
    except issue:
        return .failure(BoundedFailureReason[SchemaIssue, 0].expected(issue^))


def _admit_encode[
    T: Movable & Deinitable, R: HasMemory
](var input: _OwnedInput[T], mut env: R) -> BoundedExit[
    _OwnedInput[T], SchemaIssue, 0
]:
    try:
        if input.context:
            input.context.value().visit()
        return .success(input^)
    except issue:
        return .failure(BoundedFailureReason[SchemaIssue, 0].expected(issue^))


def _decode[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
    Decode: def(var Encoded, var Optional[ParseContext]) -> Effect[
        A, SchemaIssue, D
    ],
    Encode: def(var A, var Optional[ParseContext]) -> Effect[
        Encoded, SchemaIssue, R
    ],
](
    directions: SharedSlot[_Directions[A, Encoded, D, R, Decode, Encode]],
    var input: _OwnedInput[Encoded],
    mut env: D,
) -> Effect[A, SchemaIssue, D]:
    var value, context = input^.unpack()
    return directions.value().decode(value^, context^)


@fieldwise_init
struct _CheckOutput[T: Movable & Deinitable](Movable):
    var value: Self.T
    var context: Optional[ParseContext]

    def unpack(deinit self) -> Tuple[Self.T, Optional[ParseContext]]:
        return self.value^, self.context^


def _check_encoded[
    T: Movable & Deinitable, R: HasMemory
](var input: _CheckOutput[T], mut env: R) -> BoundedExit[T, SchemaIssue, 0]:
    var value, context = input^.unpack()
    try:
        if context:
            _check_representation(value, context.value())
        return .success(value^)
    except issue:
        return .failure(BoundedFailureReason[SchemaIssue, 0].expected(issue^))


@fieldwise_init
struct _EncodePlan[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
    Decode: def(var Encoded, var Optional[ParseContext]) -> Effect[
        A, SchemaIssue, D
    ],
    Encode: def(var A, var Optional[ParseContext]) -> Effect[
        Encoded, SchemaIssue, R
    ],
](Movable):
    var directions: SharedSlot[
        _Directions[
            Self.A, Self.Encoded, Self.D, Self.R, Self.Decode, Self.Encode
        ]
    ]
    var memory: PreparedMemory


@fieldwise_init
struct _PostCheck(Movable):
    var context: Optional[ParseContext]
    var memory: PreparedMemory


def _post_check[
    T: Movable & Deinitable, R: HasMemory
](plan: _PostCheck, var value: T, mut env: R) -> Effect[T, SchemaIssue, R]:
    var context: Optional[ParseContext] = None
    try:
        if plan.context:
            context = plan.context.value().try_clone()
        var memory = plan.memory.try_clone()
        return Effect[T, SchemaIssue, R].leaf_once_bounded[
            _CheckOutput[T], 0, _check_encoded[T, R], _memory
        ](_CheckOutput[T](value^, context^), memory)
    except error:
        return .refused(error^, _memory)


def _encode[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
    Decode: def(var Encoded, var Optional[ParseContext]) -> Effect[
        A, SchemaIssue, D
    ],
    Encode: def(var A, var Optional[ParseContext]) -> Effect[
        Encoded, SchemaIssue, R
    ],
](
    plan: _EncodePlan[A, Encoded, D, R, Decode, Encode],
    var input: _OwnedInput[A],
    mut env: R,
) -> Effect[Encoded, SchemaIssue, R]:
    var value, context = input^.unpack()
    var checked: Optional[ParseContext] = None
    if context:
        try:
            checked = context.value().try_clone()
        except error:
            return .refused(error^, _memory)
    var source = plan.directions.value().encode(value^, context^)
    # Retain the exact traversal state through the user's possibly pending
    # encoder, then check its returned representation before publishing it.
    try:
        var memory = plan.memory.try_clone()
        return source^.bind_with[
            _PostCheck, Encoded, _post_check[Encoded, R], _memory
        ](_PostCheck(checked^, memory.try_clone()), memory)
    except error:
        return .refused(error^, _memory)


def _validate_owned[
    A: Movable & Deinitable, R: HasMemory
](
    validation: OwnedValidation[A, R], var input: _OwnedInput[A], mut env: R
) -> Effect[A, SchemaIssue, R]:
    var value, context = input^.unpack()
    return validation.call(value^, context^)


@fieldwise_init
struct _WriteInput[A: Movable & Deinitable](Movable):
    var value: Self.A
    var writer: JsonWriter

    def unpack(deinit self) -> Tuple[Self.A, JsonWriter]:
        return self.value^, self.writer^


def _write_input[
    A: Movable & Deinitable, R: HasMemory
](var input: _WriteInput[A], mut env: R) -> BoundedExit[
    _WriteInput[A], SchemaIssue, 0
]:
    return .success(input^)


def _write_owned[
    A: Movable & Deinitable, R: HasMemory
](writing: OwnedWriter[A, R], var input: _WriteInput[A], mut env: R) -> Effect[
    JsonWriter, SchemaIssue, R
]:
    var value, writer = input^.unpack()
    return writing.call(value^, writer^)


def _complete_written[
    R: HasMemory
](
    boundary: SharedSlot[WriterBoundary],
    var outcome: Outcome[JsonWriter, FailureReason[SchemaIssue]],
) -> Outcome[JsonWriter, FailureReason[SchemaIssue]]:
    var writer: JsonWriter
    try:
        writer = outcome^.take()
    except reason:
        return .failure(reason^)
    try:
        writer.complete_value(boundary.value())
        return .success(writer^)
    except issue:
        writer.poison()
        return .failure(FailureReason[SchemaIssue].expected(issue^))


@fieldwise_init
struct CallbackCodec[
    AType: Movable & Deinitable,
    EncodedType: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
    Decode: def(var EncodedType, var Optional[ParseContext]) -> Effect[
        AType, SchemaIssue, D
    ],
    Encode: def(var AType, var Optional[ParseContext]) -> Effect[
        EncodedType, SchemaIssue, R
    ],
](HasSchemaAst, RawCodec):
    comptime A = Self.AType
    comptime Encoded = Self.EncodedType
    comptime DecodeEnv = Self.D
    comptime EncodeEnv = Self.R
    comptime Directions = _Directions[
        Self.A, Self.Encoded, Self.D, Self.R, Self.Decode, Self.Encode
    ]
    var metadata: SchemaAst
    var directions: SharedSlot[Self.Directions]
    var validation: Optional[OwnedValidation[Self.A, Self.R]]
    var writing: Optional[OwnedWriter[Self.A, Self.R]]
    var default_validation: Optional[BorrowedDefault[Self.A]]

    @staticmethod
    def with_context(
        var metadata: SchemaAst,
        var decode: Self.Decode,
        var encode: Self.Encode,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(
            metadata^,
            memory.reserve[Self.Directions]()
            .initialize(Self.Directions(decode^, encode^))
            .share(),
            None,
            None,
            None,
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self.metadata

    def try_clone(self) raises MemoryError -> Self:
        var validation: Optional[OwnedValidation[Self.A, Self.R]] = None
        var writing: Optional[OwnedWriter[Self.A, Self.R]] = None
        if self.validation:
            validation = self.validation.value().try_clone()
        if self.writing:
            writing = self.writing.value().try_clone()
        var default_validation: Optional[BorrowedDefault[Self.A]] = None
        if self.default_validation:
            default_validation = self.default_validation.value().try_clone()
        return Self(
            self.metadata.try_clone(),
            self.directions.try_clone(),
            validation^,
            writing^,
            default_validation^,
        )

    def annotate(
        deinit self, name: StringSpan, value: StringSpan, memory: PreparedMemory
    ) raises SchemaIssue -> Self:
        self.metadata = self.metadata.annotate_named(name, value, memory)
        return self^

    def with_default_witness[
        C: ContextualCodec
    ](
        deinit self, var codec: C, memory: PreparedMemory
    ) raises MemoryError -> Self where (C.A == Self.A):
        if codec.has_default_validator():
            self.default_validation = BorrowedDefault[Self.A].from_codec(
                codec^, memory
            )
        return self^

    def has_default_validator(self) -> Bool:
        return Bool(self.default_validation)

    def validate_default(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        var retained: Optional[ParseContext]
        try:
            retained = context.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        self.validate_default_in_ref(value, retained)

    def validate_default_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if self.default_validation:
            self.default_validation.value().call(value, context)
            return
        if context:
            context.value().visit()
        raise SchemaIssue(SchemaIssueKind.missing_validator)

    def with_context_validator[
        F: def(var Self.A, var Optional[ParseContext]) -> Effect[
            Self.A, SchemaIssue, Self.R
        ]
    ](
        deinit self, var callback: F, memory: PreparedMemory
    ) raises MemoryError -> Self:
        self.validation = OwnedValidation[Self.A, Self.R].new(callback^, memory)
        return self^

    def with_validator[
        F: def(var Self.A) -> Effect[Self.A, SchemaIssue, Self.R]
    ](
        deinit self, var callback: F, memory: PreparedMemory
    ) raises MemoryError -> Self:
        self.validation = OwnedValidation[Self.A, Self.R].simple(
            callback^, memory
        )
        return self^

    def with_writer[
        F: def(var Self.A, var JsonWriter) -> Effect[
            JsonWriter, SchemaIssue, Self.R
        ]
    ](
        deinit self, var callback: F, memory: PreparedMemory
    ) raises MemoryError -> Self:
        self.writing = OwnedWriter[Self.A, Self.R].new(callback^, memory)
        return self^

    def has_validator(self) -> Bool:
        return Bool(self.validation)

    def has_writer(self) -> Bool:
        return Bool(self.writing)

    def decode(
        self, var value: Self.Encoded, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.D]:
        return self.decode_in(value^, None, construction)

    def encode(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.Encoded, SchemaIssue, Self.R]:
        return self.encode_in(value^, None, construction)

    def validate_once(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.R]:
        return self.validate_in(value^, None, construction)

    def decode_raw(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.D]:
        return self.directions.value().decode(value^, context^)

    def encode_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.R]:
        return self.directions.value().encode(value^, context^)

    def validate_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.R]:
        if self.validation:
            return self.validation.value().call(value^, context^)
        var absent: Optional[ParseContext] = None
        return Effect[Self.A, SchemaIssue, Self.R].leaf_once_bounded[
            Tuple[Self.A, Optional[ParseContext]],
            0,
            _missing_context_validation[Self.A, Self.R],
            _memory,
        ]((value^, absent^), construction)

    def write_raw(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.R]:
        if self.writing:
            return self.writing.value().call(value^, writer^)
        return Effect[JsonWriter, SchemaIssue, Self.R].leaf_once_bounded[
            Tuple[Self.A, JsonWriter],
            0,
            _missing_context_writer[Self.A, Self.R],
            _memory,
        ]((value^, writer^), construction)

    def validate_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.R]:
        if not self.validation:
            return Effect[Self.A, SchemaIssue, Self.R].leaf_once_bounded[
                Tuple[Self.A, Optional[ParseContext]],
                0,
                _missing_context_validation[Self.A, Self.R],
                _memory,
            ]((value^, context^), construction)
        try:
            var validation = self.validation.value().try_clone()
            var input = Effect[
                _OwnedInput[Self.A], SchemaIssue, Self.R
            ].leaf_once_bounded[
                _OwnedInput[Self.A], 0, _admit_encode[Self.A, Self.R], _memory
            ](
                _OwnedInput(value^, context^), construction
            )
            return input^.bind_with[
                OwnedValidation[Self.A, Self.R],
                Self.A,
                _validate_owned[Self.A, Self.R],
                _memory,
            ](validation^, construction)
        except error:
            return .refused(error^, _memory)

    def write_into_once(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.R]:
        if not self.writing:
            return Effect[JsonWriter, SchemaIssue, Self.R].leaf_bounded[
                NoneType, 0, _missing_writer[Self.R], _memory
            ](None, construction)
        var boundary: WriterBoundary
        try:
            boundary = writer.boundary()
        except issue:
            return Effect[JsonWriter, SchemaIssue, Self.R].from_result_once[
                _memory
            ](Outcome[JsonWriter, SchemaIssue].failure(issue^), construction)
        try:
            var held = (
                construction.reserve[WriterBoundary]()
                .initialize(boundary^)
                .share()
            )
            var writing = self.writing.value().try_clone()
            var input = Effect[
                _WriteInput[Self.A], SchemaIssue, Self.R
            ].leaf_once_bounded[
                _WriteInput[Self.A], 0, _write_input[Self.A, Self.R], _memory
            ](
                _WriteInput(value^, writer^), construction
            )
            var output = input^.bind_with[
                OwnedWriter[Self.A, Self.R],
                JsonWriter,
                _write_owned[Self.A, Self.R],
                _memory,
            ](writing^, construction)
            return output^.fold_exit_with[
                SharedSlot[WriterBoundary],
                JsonWriter,
                SchemaIssue,
                _complete_written[Self.R],
                _memory,
            ](held^, construction)
        except error:
            return .refused(error^, _memory)

    def decode_in(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.D]:
        try:
            var retained = self.directions.try_clone()
            var input = Effect[
                _OwnedInput[Self.Encoded], SchemaIssue, Self.D
            ].leaf_once_bounded[
                _OwnedInput[Self.Encoded],
                0,
                _admit_decode[Self.Encoded, Self.D],
                _memory,
            ](
                _OwnedInput(value^, context^), construction
            )
            return input^.bind_with[
                SharedSlot[Self.Directions],
                Self.A,
                _decode[
                    Self.A,
                    Self.Encoded,
                    Self.D,
                    Self.R,
                    Self.Decode,
                    Self.Encode,
                ],
                _memory,
            ](retained^, construction)
        except error:
            return .refused(error^, _memory)

    def encode_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.R]:
        try:
            var plan = _EncodePlan[
                Self.A, Self.Encoded, Self.D, Self.R, Self.Decode, Self.Encode
            ](self.directions.try_clone(), construction.try_clone())
            var input = Effect[
                _OwnedInput[Self.A], SchemaIssue, Self.R
            ].leaf_once_bounded[
                _OwnedInput[Self.A], 0, _admit_encode[Self.A, Self.R], _memory
            ](
                _OwnedInput(value^, context^), construction
            )
            return input^.bind_with[
                _EncodePlan[
                    Self.A,
                    Self.Encoded,
                    Self.D,
                    Self.R,
                    Self.Decode,
                    Self.Encode,
                ],
                Self.Encoded,
                _encode[
                    Self.A,
                    Self.Encoded,
                    Self.D,
                    Self.R,
                    Self.Decode,
                    Self.Encode,
                ],
                _memory,
            ](plan^, construction)
        except error:
            return .refused(error^, _memory)
