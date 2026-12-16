"""Published typed codec fixed points with weak recursive back edges."""
from std.atomic import Atomic
from std.utils import Variant
from ..codec import ReusablePureCodec, RawPureCodec, UnconfiguredCodec
from ..ast import HasSchemaAst, SchemaAst, SchemaShape, SchemaReference
from ..ast_text import SchemaText
from ..context import ParseContext
from ..issue import SchemaIssue, SchemaIssueKind
from ..owned_writer import JsonWriter
from .boxed import BoxedPureCodec
from ...core.outcome import Outcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, SharedSlot, WeakSlot, MemoryError


@fieldwise_init
struct _PureTarget[A: Movable & Deinitable, Encoded: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var body: Optional[BoxedPureCodec[Self.A, Self.Encoded]]
    var published: Atomic[Int64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[BoxedPureCodec[Self.A, Self.Encoded]]()


@fieldwise_init
struct _PureOwner[A: Movable & Deinitable, Encoded: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var owner: Variant[
        SharedSlot[_PureTarget[Self.A, Self.Encoded]],
        WeakSlot[_PureTarget[Self.A, Self.Encoded]],
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_PureTarget[Self.A, Self.Encoded]]()

    def try_clone(self) raises MemoryError -> Self:
        if self.owner.isa[SharedSlot[_PureTarget[Self.A, Self.Encoded]]]():
            return Self(
                Variant[
                    SharedSlot[_PureTarget[Self.A, Self.Encoded]],
                    WeakSlot[_PureTarget[Self.A, Self.Encoded]],
                ](
                    self.owner[
                        SharedSlot[_PureTarget[Self.A, Self.Encoded]]
                    ].try_clone()
                )
            )
        return Self(
            Variant[
                SharedSlot[_PureTarget[Self.A, Self.Encoded]],
                WeakSlot[_PureTarget[Self.A, Self.Encoded]],
            ](
                self.owner[
                    WeakSlot[_PureTarget[Self.A, Self.Encoded]]
                ].try_clone()
            )
        )

    def acquire(
        self,
    ) raises SchemaIssue -> SharedSlot[_PureTarget[Self.A, Self.Encoded]]:
        var retained: Optional[SharedSlot[_PureTarget[Self.A, Self.Encoded]]]
        try:
            if self.owner.isa[SharedSlot[_PureTarget[Self.A, Self.Encoded]]]():
                return self.owner[
                    SharedSlot[_PureTarget[Self.A, Self.Encoded]]
                ].try_clone()
            retained = self.owner[
                WeakSlot[_PureTarget[Self.A, Self.Encoded]]
            ].upgrade()
        except error:
            raise SchemaIssue.backing(error)
        if retained:
            return retained.take()
        raise SchemaIssue(SchemaIssueKind.invalid_definition)


@fieldwise_init
struct _PureReference[
    Value: Movable & Deinitable, EncodedType: Movable & Deinitable
](HasSchemaAst, RawPureCodec, UnconfiguredCodec):
    comptime A = Self.Value
    comptime Encoded = Self.EncodedType
    var metadata: SchemaAst
    var target: _PureOwner[Self.A, Self.Encoded]
    var validator: Bool
    var writer: Bool
    var reference: Bool

    def ast(ref self) -> ref[self] SchemaAst:
        return self.metadata

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.metadata.try_clone(),
            self.target.try_clone(),
            self.validator,
            self.writer,
            self.reference,
        )

    def _published(
        self,
    ) raises SchemaIssue -> SharedSlot[_PureTarget[Self.A, Self.Encoded]]:
        var target = self.target.acquire()
        if target.value().published.load() == 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return target^

    def decode_callback_ref(
        self, value: Self.Encoded, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        var target = self._published()
        return target.value().body.value().decode_in_ref(value, context)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.Encoded:
        var target = self._published()
        return target.value().body.value().encode_in_ref(value, context)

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
        return self.validator

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if not self.validator:
            raise SchemaIssue(SchemaIssueKind.missing_validator)
        var target = self._published()
        target.value().body.value().validate_in_ref(value, context)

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
        return self.writer

    def write_raw_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        var target = self._published()
        if not target.value().body.value().has_writer():
            raise SchemaIssue(
                SchemaIssueKind.missing_validator if self.reference else SchemaIssueKind.invalid_definition
            )
        target.value().body.value().write_raw_ref(value, writer)


def recursive_pure[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    Shape: def(var SchemaReference) raises SchemaIssue -> SchemaShape,
    Build: def(var BoxedPureCodec[A, Encoded]) -> Outcome[
        BoxedPureCodec[A, Encoded], SchemaIssue
    ],
](
    var name: SchemaText, shape: Shape, var build: Build, memory: PreparedMemory
) raises SchemaIssue -> BoxedPureCodec[A, Encoded]:
    var metadata = SchemaAst.recursive(name^, shape, memory)
    var target: SharedSlot[_PureTarget[A, Encoded]]
    var weak: WeakSlot[_PureTarget[A, Encoded]]
    var reference_ast: SchemaAst
    try:
        target = (
            memory.reserve[_PureTarget[A, Encoded]]()
            .initialize(_PureTarget[A, Encoded](None, Atomic[Int64](0)))
            .share()
        )
        weak = target.downgrade()
        reference_ast = metadata.try_clone()
    except error:
        raise SchemaIssue.backing(error)
    var reference: BoxedPureCodec[A, Encoded]
    try:
        var owner = _PureOwner[A, Encoded](
            Variant[
                SharedSlot[_PureTarget[A, Encoded]],
                WeakSlot[_PureTarget[A, Encoded]],
            ](weak^)
        )
        reference = BoxedPureCodec[A, Encoded].from_codec(
            _PureReference[A, Encoded](
                reference_ast^, owner^, True, True, True
            ),
            memory,
        )
    except error:
        raise SchemaIssue.backing(error)
    var body = build(reference^).take()
    var validator = body.has_type_validator()
    var writer = body.has_writer()
    # Publication is the sole mutation. Weak readers reject the unpublished
    # generation; the immutable body remains pinned by each acquired owner.
    target._unsafe_mut_pointer()[].body = body^
    target._unsafe_mut_pointer()[].published.store(1)
    try:
        var owner = _PureOwner[A, Encoded](
            Variant[
                SharedSlot[_PureTarget[A, Encoded]],
                WeakSlot[_PureTarget[A, Encoded]],
            ](target^)
        )
        return BoxedPureCodec[A, Encoded].from_codec(
            _PureReference[A, Encoded](
                metadata^, owner^, validator, writer, False
            ),
            memory,
        )
    except error:
        raise SchemaIssue.backing(error)


def recursive_pure_named[
    A: Movable & Deinitable,
    Encoded: Movable & Deinitable,
    Shape: def(var SchemaReference) raises SchemaIssue -> SchemaShape,
    Build: def(var BoxedPureCodec[A, Encoded]) -> Outcome[
        BoxedPureCodec[A, Encoded], SchemaIssue
    ],
](
    name: StringSpan, shape: Shape, var build: Build, memory: PreparedMemory
) raises SchemaIssue -> BoxedPureCodec[A, Encoded]:
    var retained: SchemaText
    try:
        retained = SchemaText.from_text(name, memory)
    except error:
        raise SchemaIssue.backing(error)
    return recursive_pure[A, Encoded, Shape, Build](
        retained^, shape, build^, memory
    )
