"""Pure borrowed directions lifted into selected one-shot prepared leaves."""
from ..codec import (
    ReusablePureCodec,
    ValidatingCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec,
    JsonWritingCodec,
)
from ..prepared_codec import PreparedCodec
from ..ast import HasSchemaAst, SchemaAst
from ..context import ParseContext
from ..issue import SchemaIssue, SchemaIssueKind
from ..owned_writer import JsonWriter
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError, PreparedMemory, SharedSlot
from ...memory.admission import BoundedExit, BoundedFailureReason


@fieldwise_init
struct _Input[
    C: ReusablePureCodec,
    T: Movable & Deinitable,
    X: Movable & Deinitable,
    F: def(var SchemaIssue) -> X,
](Movable, UnsafeAuditedCapture):
    var codec: Self.C
    var value: Self.T
    var context: Optional[ParseContext]
    var mapper: SharedSlot[Self.F]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.T]()
        require_owned_capture[Self.F]()

    def unpack(
        deinit self,
    ) -> Tuple[Self.C, Self.T, Optional[ParseContext], SharedSlot[Self.F]]:
        return self.codec^, self.value^, self.context^, self.mapper^


def _decode[
    C: ReusablePureCodec,
    X: Movable & Deinitable,
    R: HasMemory,
    F: def(var SchemaIssue) -> X,
](var input: _Input[C, C.Encoded, X, F], mut env: R) -> BoundedExit[C.A, X, 0]:
    var codec, value, context, mapper = input^.unpack()
    try:
        return .success(codec.decode_in_ref(value, context))
    except issue:
        return .failure(
            BoundedFailureReason[X, 0].expected(mapper.value()(issue^))
        )


def _encode[
    C: ReusablePureCodec,
    X: Movable & Deinitable,
    R: HasMemory,
    F: def(var SchemaIssue) -> X,
](var input: _Input[C, C.A, X, F], mut env: R) -> BoundedExit[C.Encoded, X, 0]:
    var codec, value, context, mapper = input^.unpack()
    try:
        return .success(codec.encode_in_ref(value, context))
    except issue:
        return .failure(
            BoundedFailureReason[X, 0].expected(mapper.value()(issue^))
        )


def _validate[
    C: ReusablePureCodec,
    X: Movable & Deinitable,
    R: HasMemory,
    F: def(var SchemaIssue) -> X,
](var input: _Input[C, C.A, X, F], mut env: R) -> BoundedExit[C.A, X, 0]:
    var codec, value, context, mapper = input^.unpack()
    try:
        codec.validate_in_ref(value, context)
        return .success(value^)
    except issue:
        return .failure(
            BoundedFailureReason[X, 0].expected(mapper.value()(issue^))
        )


@fieldwise_init
struct _Write[
    C: ReusablePureCodec, X: Movable & Deinitable, F: def(var SchemaIssue) -> X
](Movable):
    var codec: Self.C
    var value: Self.C.A
    var writer: JsonWriter
    var mapper: SharedSlot[Self.F]

    def unpack(
        deinit self,
    ) -> Tuple[Self.C, Self.C.A, JsonWriter, SharedSlot[Self.F]]:
        return self.codec^, self.value^, self.writer^, self.mapper^


def _write[
    C: ReusablePureCodec,
    X: Movable & Deinitable,
    R: HasMemory,
    F: def(var SchemaIssue) -> X,
](var input: _Write[C, X, F], mut env: R) -> BoundedExit[JsonWriter, X, 0]:
    var codec, value, writer, mapper = input^.unpack()
    try:
        if not codec.has_writer():
            raise SchemaIssue(SchemaIssueKind.missing_writer)
        codec.write_json_ref(value, writer)
        return .success(writer^)
    except issue:
        return .failure(
            BoundedFailureReason[X, 0].expected(mapper.value()(issue^))
        )


@fieldwise_init
struct PreparedPureCodec[
    C: ReusablePureCodec & HasSchemaAst,
    X: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
    F: def(var SchemaIssue) -> X,
](PreparedCodec):
    comptime A = Self.C.A
    comptime Encoded = Self.C.Encoded
    comptime Error = Self.X
    comptime DecodeEnv = Self.D
    comptime EncodeEnv = Self.R
    var codec: Self.C
    var mapper: SharedSlot[Self.F]

    @staticmethod
    def new(
        var codec: Self.C, var mapper: Self.F, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(
            codec^, memory.reserve[Self.F]().initialize(mapper^).share()
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self.codec.ast()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.codec.try_clone(), self.mapper.try_clone())

    def map_schema_issue(self, var issue: SchemaIssue) -> Self.Error:
        return self.mapper.value()(issue^)

    def has_validator(self) -> Bool:
        return self.codec.has_type_validator()

    def has_default_validator(self) -> Bool:
        return self.codec.has_type_validator()

    def has_writer(self) -> Bool:
        return self.codec.has_writer()

    def validate_default_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises Self.Error:
        try:
            self.codec.validate_in_ref(value, context)
        except issue:
            raise self.map_schema_issue(issue^)

    def decode(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.D],
    ) -> Effect[Self.A, Self.Error, Self.D]:
        try:
            var input = _Input[Self.C, Self.Encoded, Self.X, Self.F](
                self.codec.try_clone(),
                value^,
                context^,
                self.mapper.try_clone(),
            )
            return Effect[
                Self.A, Self.X, Self.D
            ].leaf_once_bounded_with_storage[
                _Input[Self.C, Self.Encoded, Self.X, Self.F],
                0,
                _decode[Self.C, Self.X, Self.D, Self.F],
            ](
                construction, input^
            )
        except error:
            return .construction_refused(construction, error^)

    def encode(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.R],
    ) -> Effect[Self.Encoded, Self.Error, Self.R]:
        try:
            var input = _Input[Self.C, Self.A, Self.X, Self.F](
                self.codec.try_clone(),
                value^,
                context^,
                self.mapper.try_clone(),
            )
            return Effect[
                Self.Encoded, Self.X, Self.R
            ].leaf_once_bounded_with_storage[
                _Input[Self.C, Self.A, Self.X, Self.F],
                0,
                _encode[Self.C, Self.X, Self.R, Self.F],
            ](
                construction, input^
            )
        except error:
            return .construction_refused(construction, error^)

    def validate(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        construction: EffectConstruction[Self.Error, Self.R],
    ) -> Effect[Self.A, Self.Error, Self.R]:
        try:
            var input = _Input[Self.C, Self.A, Self.X, Self.F](
                self.codec.try_clone(),
                value^,
                context^,
                self.mapper.try_clone(),
            )
            return Effect[
                Self.A, Self.X, Self.R
            ].leaf_once_bounded_with_storage[
                _Input[Self.C, Self.A, Self.X, Self.F],
                0,
                _validate[Self.C, Self.X, Self.R, Self.F],
            ](
                construction, input^
            )
        except error:
            return .construction_refused(construction, error^)

    def write(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        construction: EffectConstruction[Self.Error, Self.R],
    ) -> Effect[JsonWriter, Self.Error, Self.R]:
        try:
            var input = _Write[Self.C, Self.X, Self.F](
                self.codec.try_clone(), value^, writer^, self.mapper.try_clone()
            )
            return Effect[
                JsonWriter, Self.X, Self.R
            ].leaf_once_bounded_with_storage[
                _Write[Self.C, Self.X, Self.F],
                0,
                _write[Self.C, Self.X, Self.R, Self.F],
            ](
                construction, input^
            )
        except error:
            return .construction_refused(construction, error^)
