"""Typed effectful fixed points with weak, unpublished-safe backedges."""
from std.atomic import Atomic
from std.utils import Variant
from ..effect import RawCodec, _memory
from ..ast import SchemaAst, SchemaShape, SchemaReference
from ..ast_text import SchemaText
from ..context import ParseContext
from ..issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ..owned_writer import JsonWriter
from .boxed_effect import BoxedCodec
from .directions import CallbackCodec
from ...core.computation import Effect
from ...core.outcome import Outcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    HasMemory,
    PreparedMemory,
    SharedSlot,
    WeakSlot,
    SharedErasedLease,
    MemoryError,
)


def _missing(kind: Int) -> SchemaIssue:
    var issue = SchemaIssue(kind)
    if kind == SchemaIssueKind.unsupported_representation:
        issue.detail = IssueSegment(kind=0, literal="direct_json_writer")
    return issue^


@fieldwise_init
struct _Target[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var body: Optional[BoxedCodec[Self.A, Self.Encoded, Self.D, Self.R]]
    var published: Atomic[Int64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            BoxedCodec[Self.A, Self.Encoded, Self.D, Self.R]
        ]()


@fieldwise_init
struct _Owner[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    comptime Target = _Target[Self.A, Self.Encoded, Self.D, Self.R]
    var owner: Variant[SharedSlot[Self.Target], WeakSlot[Self.Target]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Target]()

    def try_clone(self) raises MemoryError -> Self:
        if self.owner.isa[SharedSlot[Self.Target]]():
            return Self(
                Variant[SharedSlot[Self.Target], WeakSlot[Self.Target]](
                    self.owner[SharedSlot[Self.Target]].try_clone()
                )
            )
        return Self(
            Variant[SharedSlot[Self.Target], WeakSlot[Self.Target]](
                self.owner[WeakSlot[Self.Target]].try_clone()
            )
        )

    def acquire(
        self, missing: Int
    ) raises SchemaIssue -> SharedSlot[Self.Target]:
        var target: Optional[SharedSlot[Self.Target]]
        try:
            if self.owner.isa[SharedSlot[Self.Target]]():
                target = self.owner[SharedSlot[Self.Target]].try_clone()
            else:
                target = self.owner[WeakSlot[Self.Target]].upgrade()
        except error:
            raise SchemaIssue.backing(error)
        if target:
            if target.value().value().published.load() != 0:
                return target.take()
        raise _missing(missing)


@fieldwise_init
struct _Forward[C: RawCodec](RawCodec, UnsafeAuditedCapture):
    comptime A = Self.C.A
    comptime Encoded = Self.C.Encoded
    comptime DecodeEnv = Self.C.DecodeEnv
    comptime EncodeEnv = Self.C.EncodeEnv
    var callbacks: Self.C
    var target: _Owner[Self.A, Self.Encoded, Self.DecodeEnv, Self.EncodeEnv]
    var default: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[
            _Owner[Self.A, Self.Encoded, Self.DecodeEnv, Self.EncodeEnv]
        ]()

    def ast(ref self) -> ref[self] SchemaAst:
        return self.callbacks.ast()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.callbacks.try_clone(), self.target.try_clone(), self.default
        )

    def has_validator(self) -> Bool:
        return self.callbacks.has_validator()

    def has_writer(self) -> Bool:
        return self.callbacks.has_writer()

    def has_default_validator(self) -> Bool:
        return self.default

    def validate_default_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if not self.default:
            raise SchemaIssue(SchemaIssueKind.missing_validator)
        var target = self.target.acquire(SchemaIssueKind.missing_validator)
        target.value().body.value().validate_default_in_ref(value, context)

    def validate_default(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        var retained: Optional[ParseContext]
        try:
            retained = context.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        self.validate_default_in_ref(value, retained)

    def decode(
        self, var value: Self.Encoded, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        return self.callbacks.decode(value^, construction)

    def encode(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        return self.callbacks.encode(value^, construction)

    def validate_once(
        self, var value: Self.A, mut construction: PreparedMemory
    ) -> Effect[Self.A, SchemaIssue, Self.EncodeEnv]:
        return self.callbacks.validate_once(value^, construction)

    def decode_in(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        return self.callbacks.decode_in(value^, context^, construction)

    def encode_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        return self.callbacks.encode_in(value^, context^, construction)

    def validate_in(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.EncodeEnv]:
        return self.callbacks.validate_in(value^, context^, construction)

    def write_into_once(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.EncodeEnv]:
        return self.callbacks.write_into_once(value^, writer^, construction)

    def decode_raw(
        self,
        var value: Self.Encoded,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.DecodeEnv]:
        return self.callbacks.decode_raw(value^, context^, construction)

    def encode_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.Encoded, SchemaIssue, Self.EncodeEnv]:
        return self.callbacks.encode_raw(value^, context^, construction)

    def validate_raw(
        self,
        var value: Self.A,
        var context: Optional[ParseContext],
        mut construction: PreparedMemory,
    ) -> Effect[Self.A, SchemaIssue, Self.EncodeEnv]:
        return self.callbacks.validate_raw(value^, context^, construction)

    def write_raw(
        self,
        var value: Self.A,
        var writer: JsonWriter,
        mut construction: PreparedMemory,
    ) -> Effect[JsonWriter, SchemaIssue, Self.EncodeEnv]:
        return self.callbacks.write_raw(value^, writer^, construction)


# _wrap installs the exact _Owner[A, Encoded, D, R] behind each retained
# callback owner. Only callback-descriptor custody is erased; payloads and
# environment roles retain their static types throughout the Effect graph.
@fieldwise_init
struct _Decode[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
](
    Movable,
    def(var Encoded, var Optional[ParseContext]) -> Effect[A, SchemaIssue, D],
):
    var target: SharedErasedLease
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.Encoded, var context: Optional[ParseContext]
    ) -> Effect[Self.A, SchemaIssue, Self.D]:
        var selected: PreparedMemory
        try:
            selected = self.memory.try_clone()
        except error:
            return .refused(error^, _memory)
        try:
            var owner = (
                self.target._unsafe_data()
                .unsafe_bitcast[
                    _Owner[Self.A, Self.Encoded, Self.D, Self.R]
                ]()[]
                .acquire(SchemaIssueKind.invalid_definition)
            )
            return (
                owner.value()
                .body.value()
                .decode_raw(value^, context^, selected)
            )
        except issue:
            return .fail_once[_memory](issue^, selected)


@fieldwise_init
struct _Encode[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
](
    Movable,
    def(var A, var Optional[ParseContext]) -> Effect[Encoded, SchemaIssue, R],
):
    var target: SharedErasedLease
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.A, var context: Optional[ParseContext]
    ) -> Effect[Self.Encoded, SchemaIssue, Self.R]:
        var selected: PreparedMemory
        try:
            selected = self.memory.try_clone()
        except error:
            return .refused(error^, _memory)
        try:
            var owner = (
                self.target._unsafe_data()
                .unsafe_bitcast[
                    _Owner[Self.A, Self.Encoded, Self.D, Self.R]
                ]()[]
                .acquire(SchemaIssueKind.invalid_definition)
            )
            return (
                owner.value()
                .body.value()
                .encode_raw(value^, context^, selected)
            )
        except issue:
            return .fail_once[_memory](issue^, selected)


@fieldwise_init
struct _Validate[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
](Movable, def(var A, var Optional[ParseContext]) -> Effect[A, SchemaIssue, R]):
    var target: SharedErasedLease
    var memory: PreparedMemory

    def __call__(
        self, var value: Self.A, var context: Optional[ParseContext]
    ) -> Effect[Self.A, SchemaIssue, Self.R]:
        var selected: PreparedMemory
        try:
            selected = self.memory.try_clone()
        except error:
            return .refused(error^, _memory)
        try:
            var owner = (
                self.target._unsafe_data()
                .unsafe_bitcast[
                    _Owner[Self.A, Self.Encoded, Self.D, Self.R]
                ]()[]
                .acquire(SchemaIssueKind.missing_validator)
            )
            if not owner.value().body.value().has_validator():
                raise SchemaIssue(SchemaIssueKind.missing_validator)
            return (
                owner.value()
                .body.value()
                .validate_raw(value^, context^, selected)
            )
        except issue:
            return .fail_once[_memory](issue^, selected)


@fieldwise_init
struct _Write[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
](Movable, def(var A, var JsonWriter) -> Effect[JsonWriter, SchemaIssue, R]):
    var target: SharedErasedLease
    var memory: PreparedMemory
    var missing: Int

    def __call__(
        self, var value: Self.A, var output: JsonWriter
    ) -> Effect[JsonWriter, SchemaIssue, Self.R]:
        var selected: PreparedMemory
        try:
            selected = self.memory.try_clone()
        except error:
            return .refused(error^, _memory)
        try:
            var owner = (
                self.target._unsafe_data()
                .unsafe_bitcast[
                    _Owner[Self.A, Self.Encoded, Self.D, Self.R]
                ]()[]
                .acquire(self.missing)
            )
            if not owner.value().body.value().has_writer():
                raise _missing(self.missing)
            return (
                owner.value().body.value().write_raw(value^, output^, selected)
            )
        except issue:
            return .fail_once[_memory](issue^, selected)


def _wrap[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
](
    var metadata: SchemaAst,
    var target: _Owner[A, Encoded, D, R],
    validator: Bool,
    writer: Bool,
    default: Bool,
    reference: Bool,
    memory: PreparedMemory,
) raises MemoryError -> BoxedCodec[A, Encoded, D, R]:
    var captured = (
        memory.reserve[_Owner[A, Encoded, D, R]]()
        .initialize(target.try_clone())
        .erase()
        .share()
    )
    var decode = _Decode[A, Encoded, D, R](
        captured.try_clone(), memory.try_clone()
    )
    var encode = _Encode[A, Encoded, D, R](
        captured.try_clone(), memory.try_clone()
    )
    var callbacks = CallbackCodec[
        A, Encoded, D, R, type_of(decode), type_of(encode)
    ].with_context(metadata^, decode^, encode^, memory)
    if validator:
        callbacks = callbacks^.with_context_validator(
            _Validate[A, Encoded, D, R](
                captured.try_clone(), memory.try_clone()
            ),
            memory,
        )
    if writer:
        var missing = (
            SchemaIssueKind.unsupported_representation if reference else SchemaIssueKind.invalid_definition
        )
        callbacks = callbacks^.with_writer(
            _Write[A, Encoded, D, R](
                captured.try_clone(), memory.try_clone(), missing
            ),
            memory,
        )
    var boxed = BoxedCodec[A, Encoded, D, R].from_codec(callbacks^, memory)
    return BoxedCodec[A, Encoded, D, R].from_codec(
        _Forward[BoxedCodec[A, Encoded, D, R]](boxed^, target^, default), memory
    )


def recursive_codec[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
    Shape: def(var SchemaReference) raises SchemaIssue -> SchemaShape,
    Build: def(var BoxedCodec[A, Encoded, D, R]) -> Outcome[
        BoxedCodec[A, Encoded, D, R], SchemaIssue
    ],
](
    var name: SchemaText, shape: Shape, var build: Build, memory: PreparedMemory
) raises SchemaIssue -> BoxedCodec[A, Encoded, D, R]:
    var metadata = SchemaAst.recursive(name^, shape, memory)
    comptime Target = _Target[A, Encoded, D, R]
    var target: SharedSlot[Target]
    var reference: BoxedCodec[A, Encoded, D, R]
    try:
        target = (
            memory.reserve[Target]()
            .initialize(Target(None, Atomic[Int64](0)))
            .share()
        )
        var weak = target.downgrade()
        var owner = _Owner[A, Encoded, D, R](
            Variant[SharedSlot[Target], WeakSlot[Target]](weak^)
        )
        reference = _wrap(
            metadata.try_clone(), owner^, True, True, False, True, memory
        )
    except error:
        raise SchemaIssue.backing(error)
    var body = build(reference^).take()
    var validator = body.has_validator()
    var writer = body.has_writer()
    var default = body.has_default_validator()
    # One publication; acquired readers observe the immutable installed body.
    target._unsafe_mut_pointer()[].body = body^
    target._unsafe_mut_pointer()[].published.store(1)
    try:
        var owner = _Owner[A, Encoded, D, R](
            Variant[SharedSlot[Target], WeakSlot[Target]](target^)
        )
        return _wrap(
            metadata^, owner^, validator, writer, default, False, memory
        )
    except error:
        raise SchemaIssue.backing(error)


def recursive_codec_named[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    D: HasMemory,
    R: HasMemory,
    Shape: def(var SchemaReference) raises SchemaIssue -> SchemaShape,
    Build: def(var BoxedCodec[A, Encoded, D, R]) -> Outcome[
        BoxedCodec[A, Encoded, D, R], SchemaIssue
    ],
](
    name: StringSpan, shape: Shape, var build: Build, memory: PreparedMemory
) raises SchemaIssue -> BoxedCodec[A, Encoded, D, R]:
    var retained: SchemaText
    try:
        retained = SchemaText.from_text(name, memory)
    except error:
        raise SchemaIssue.backing(error)
    return recursive_codec[A, Encoded, D, R, Shape, Build](
        retained^, shape, build^, memory
    )
