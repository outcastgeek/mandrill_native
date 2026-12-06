"""Checked homogeneous scalar literal sets with retained unknown values."""
from std.utils import Variant
from ..codec import (
    RawPureCodec,
    ReusablePureCodec,
    ValidatingCodec,
    WritingCodec,
    JsonWritingCodec,
    UnconfiguredValidatingCodec,
)
from ..ast import HasSchemaAst, SchemaAst, SchemaShape, SchemaProperty
from ..json import JsonValue, ValueKind
from ..context import ParseContext, ParsePolicy
from ..document import admit_document
from ..json import PreparedJsonParserPool
from ..issue import SchemaIssue, SchemaIssueKind
from ..validation import check_prepared_json
from ..writer import PreparedJsonWriterPool
from ..owned_writer import JsonWriter
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError
from ...memory.buffer import PreparedValues
from ...encoding.bytes import PreparedBytes


@fieldwise_init
struct UnknownLiteralPolicy(ImplicitlyCopyable, Movable):
    var _preserve: Bool
    comptime Reject = Self(False)
    comptime Preserve = Self(True)


@fieldwise_init
struct _Known(Movable):
    var index: Int


struct LiteralEnumValue(Movable):
    var _arm: Variant[_Known, JsonValue]

    def __init__(out self, *, var arm: Variant[_Known, JsonValue]):
        self._arm = arm^

    @staticmethod
    def known(index: Int) -> Self:
        return Self(arm=Variant[_Known, JsonValue](_Known(index)))

    @staticmethod
    def unknown(var value: JsonValue) -> Self:
        return Self(arm=Variant[_Known, JsonValue](value^))

    def known_index(self) -> Optional[Int]:
        if self._arm.isa[_Known]():
            return self._arm[_Known].index
        return None

    def into_parts(deinit self) -> Variant[_Known, JsonValue]:
        return self._arm^

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[_Known]():
            return Self.known(self._arm[_Known].index)
        return Self.unknown(self._arm[JsonValue].try_clone())


struct LiteralEnumCodec(
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
):
    comptime A = LiteralEnumValue
    comptime Encoded = JsonValue
    var _literals: SharedSlot[PreparedValues[JsonValue]]
    var _templates: Optional[SharedSlot[PreparedValues[JsonValue]]]
    var _unknown: UnknownLiteralPolicy
    var _kind: Int
    var _ast: SchemaAst
    var _writers: PreparedJsonWriterPool

    def __init__(
        out self,
        *,
        var literals: SharedSlot[PreparedValues[JsonValue]],
        unknown: UnknownLiteralPolicy,
        kind: Int,
        var ast: SchemaAst,
        var writers: PreparedJsonWriterPool,
    ):
        self._literals = literals^
        self._templates = None
        self._unknown = unknown
        self._kind = kind
        self._ast = ast^
        self._writers = writers^

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def decode_callback_ref(
        self, value: Self.Encoded, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        return self.decode_unconfigured(value)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.Encoded:
        return self.encode_unconfigured(value)

    def try_clone(self) raises MemoryError -> Self:
        var result = Self(
            literals=self._literals.try_clone(),
            unknown=self._unknown,
            kind=self._kind,
            ast=self._ast.try_clone(),
            writers=self._writers.try_clone(),
        )
        if self._templates:
            result._templates = self._templates.value().try_clone()
        return result^

    def _known(self, index: Int) -> Pointer[JsonValue, origin_of(self)]:
        var data = (
            self._templates.value()
            .value()
            .as_span() if self._templates else self._literals.value()
            .as_span()
        )
        return Pointer[JsonValue, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=data[index]))
        )

    def _find(self, value: JsonValue) raises SchemaIssue -> Optional[Int]:
        from ..numbers.literal import json_equal

        ref literals = self._literals.value()
        for index in range(len(literals)):
            if json_equal(literals.as_span()[index], value):
                return index
        return None

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self.decode_unconfigured(value)

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        var found = self._find(value)
        if found:
            return LiteralEnumValue.known(found.take())
        if self._unknown._preserve and value.kind() == self._kind:
            try:
                return LiteralEnumValue.unknown(value.try_clone())
            except error:
                raise SchemaIssue.backing(error)
        raise SchemaIssue(SchemaIssueKind.literal)

    def _value(self, value: Self.A) raises SchemaIssue -> JsonValue:
        if value._arm.isa[_Known]():
            var index = value._arm[_Known].index
            if index < 0 or index >= len(self._literals.value()):
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            try:
                return self._known(index)[].try_clone()
            except error:
                raise SchemaIssue.backing(error)
        ref input = value._arm[JsonValue]
        if (
            not self._unknown._preserve
            or input.kind() != self._kind
            or self._find(input)
        ):
            raise SchemaIssue(SchemaIssueKind.literal)
        try:
            return input.try_clone()
        except error:
            raise SchemaIssue.backing(error)

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self.encode_unconfigured(value)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        return self._value(value)

    def _validate(self, value: Self.A) raises SchemaIssue:
        if value._arm.isa[_Known]():
            var index = value._arm[_Known].index
            if index < 0 or index >= len(self._literals.value()):
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            return
        ref input = value._arm[JsonValue]
        if (
            not self._unknown._preserve
            or input.kind() != self._kind
            or self._find(input)
        ):
            raise SchemaIssue(SchemaIssueKind.literal)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        self._validate(value)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self._validate(value)

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        self._validate(value)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        self._validate(value)
        if value._arm.isa[_Known]():
            self._writers.write_into(
                self._known(value._arm[_Known].index)[], output, context
            )
        else:
            self._writers.write_into(value._arm[JsonValue], output, context)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        self._validate(value)
        if value._arm.isa[_Known]():
            writer.tree(self._known(value._arm[_Known].index)[])
        else:
            writer.tree(value._arm[JsonValue])


def _check_literals(
    literals: PreparedValues[JsonValue],
) raises SchemaIssue -> Int:
    from ..numbers.literal import json_equal

    if len(literals) == 0:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var kind = literals.as_span()[0].kind()
    if kind == ValueKind.array or kind == ValueKind.object:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    for index in range(len(literals)):
        if literals.as_span()[index].kind() != kind:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        for previous in range(index):
            if json_equal(
                literals.as_span()[index], literals.as_span()[previous]
            ):
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
    return kind


def json_literal_enum(
    var literals: PreparedValues[JsonValue],
    unknown: UnknownLiteralPolicy,
    memory: PreparedMemory,
    writers: PreparedJsonWriterPool,
) raises SchemaIssue -> LiteralEnumCodec:
    var kind = _check_literals(literals)
    var shape = SchemaShape.opaque()
    if not unknown._preserve:
        var children: PreparedValues[SchemaProperty]
        try:
            children = PreparedValues[SchemaProperty](memory, len(literals))
        except error:
            raise SchemaIssue.backing(error)
        for index in range(len(literals)):
            var child = SchemaProperty.child(
                SchemaAst.new(
                    SchemaShape.literal(literals.as_span()[index]), memory
                )
            )
            try:
                children.append(child^)
            except error:
                raise SchemaIssue.backing(error)
        shape = SchemaShape.union(children^)
    var ast = SchemaAst.new(shape^, memory)
    try:
        var owner = (
            memory.reserve[PreparedValues[JsonValue]]()
            .initialize(literals^)
            .share()
        )
        return LiteralEnumCodec(
            literals=owner^,
            unknown=unknown,
            kind=kind,
            ast=ast^,
            writers=writers.try_clone(),
        )
    except error:
        raise SchemaIssue.backing(error)


comptime PreparedLiteralEnumValue = LiteralEnumValue
comptime PreparedLiteralEnumCodec = LiteralEnumCodec


def json_prepared_literal_enum(
    var literals: PreparedValues[JsonValue],
    unknown: UnknownLiteralPolicy,
    output: PreparedJsonParserPool,
    policy: ParsePolicy,
    memory: PreparedMemory,
    writers: PreparedJsonWriterPool,
) raises SchemaIssue -> LiteralEnumCodec:
    _ = _check_literals(literals)
    var codec = json_literal_enum(literals^, unknown, memory, writers)
    # Templates retain actual selected document slots, rather than retaining
    # the ordinary source document and bypassing the prepared quota.
    var templates: PreparedValues[JsonValue]
    try:
        templates = PreparedValues[JsonValue](
            memory, len(codec._literals.value())
        )
    except error:
        raise SchemaIssue.backing(error)
    for index in range(len(codec._literals.value())):
        var document = admit_document(output, policy)
        var root = document.copy_value(codec._literals.value().as_span()[index])
        var template = document^.finish(root)
        try:
            templates.append(template^)
        except error:
            raise SchemaIssue.backing(error)
    try:
        codec._templates = (
            memory.reserve[PreparedValues[JsonValue]]()
            .initialize(templates^)
            .share()
        )
    except error:
        raise SchemaIssue.backing(error)
    return codec^
