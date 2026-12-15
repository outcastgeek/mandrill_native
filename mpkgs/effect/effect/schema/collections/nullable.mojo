"""Nullable JSON callbacks descend schema depth without adding a path segment."""
from ..codec import (
    RawPureCodec,
    ReusablePureCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec,
    ValidatingCodec,
    WritingCodec,
    JsonWritingCodec,
)
from ..ast import (
    HasSchemaAst,
    SchemaAst,
    SchemaShape,
    SchemaProperty,
    PrimitiveShape,
)
from ..json import JsonValue, PreparedJsonParserPool, ValueKind
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind
from ..document import admit_document, growing_document
from ..owned_writer import JsonWriter
from ...encoding.bytes import PreparedBytes
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues
from std.builtin.rebind import rebind_var, rebind
from ._context import retain_context, descended, json_policy


struct NullableCodec[
    C: ReusablePureCodec & HasSchemaAst, managed: Bool = False
](
    HasSchemaAst,
    JsonWritingCodec where conforms_to(C, JsonWritingCodec),
    RawPureCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec where conforms_to(C, ValidatingCodec),
    WritingCodec where conforms_to(C, WritingCodec),
):
    comptime A = Optional[Self.C.A]
    comptime Encoded = JsonValue
    var element: Self.C
    var output: Optional[PreparedJsonParserPool]
    var memory: PreparedMemory
    var policy: ParsePolicy
    var _ast: SchemaAst

    def __init__(
        out self,
        var element: Self.C,
        output: PreparedJsonParserPool,
        memory: PreparedMemory,
        policy: ParsePolicy,
    ) raises SchemaIssue:
        var selected: Optional[PreparedJsonParserPool] = None
        comptime if Self.managed:
            try:
                selected = output.try_clone()
            except error:
                raise SchemaIssue.backing(error)
        self = Self._new(element^, selected^, memory, policy)

    def __init__(
        out self,
        var element: Self.C,
        memory: PreparedMemory,
        policy: ParsePolicy,
    ) raises SchemaIssue:
        comptime assert (
            not Self.managed
        ), "prepared nullable requires selected document pool"
        self = Self._new(element^, None, memory, policy)

    @staticmethod
    def _new(
        var element: Self.C,
        var output: Optional[PreparedJsonParserPool],
        memory: PreparedMemory,
        policy: ParsePolicy,
    ) raises SchemaIssue -> Self:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "nullable child encoded type must be JsonValue"
        var null_ast = SchemaAst.primitive(PrimitiveShape.null, memory)
        var children: PreparedValues[SchemaProperty]
        var selected: PreparedMemory
        try:
            children = PreparedValues[SchemaProperty](memory, 2)
            children.append(SchemaProperty.child(null_ast^))
            children.append(SchemaProperty.child(element.ast().try_clone()))
            selected = memory.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        var ast = SchemaAst.new(SchemaShape.union(children^), memory)
        return Self(
            element=element^,
            output=output^,
            memory=selected^,
            policy=policy,
            ast=ast^,
        )

    def __init__(
        out self,
        *,
        var element: Self.C,
        var output: Optional[PreparedJsonParserPool],
        var memory: PreparedMemory,
        policy: ParsePolicy,
        var ast: SchemaAst,
    ):
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "nullable child encoded type must be JsonValue"
        self.element = element^
        self.output = output^
        self.memory = memory^
        self.policy = policy
        self._ast = ast^

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def try_clone(self) raises MemoryError -> Self:
        var output: Optional[PreparedJsonParserPool] = None
        if self.output:
            output = self.output.value().try_clone()
        return Self(
            element=self.element.try_clone(),
            output=output^,
            memory=self.memory.try_clone(),
            policy=self.policy,
            ast=self._ast.try_clone(),
        )

    def has_type_validator(self) -> Bool:
        return self.element.has_type_validator()

    def has_writer(self) -> Bool:
        return self.element.has_writer()

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        var selected = retain_context(context)
        return self.decode_callback_ref(value, selected)

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        var selected: Optional[ParseContext] = None
        return self.decode_callback_ref(value, selected)

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        if value.kind() == ValueKind.null:
            return None
        var selected = descended(context)
        return self.element.decode_in_ref(
            rebind[Self.C.Encoded](value), selected
        )

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        var selected = retain_context(context)
        return self.encode_callback_ref(value, selected)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        var selected: Optional[ParseContext] = None
        return self.encode_callback_ref(value, selected)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        if value:
            var selected = descended(context)
            return rebind_var[JsonValue](
                self.element.encode_in_ref(value.value(), selected)
            )
        comptime if Self.managed:
            var document = admit_document(
                self.output.value(), json_policy(context, self.policy)
            )
            var root = document.make(
                ValueKind.null, 1, StaticString("").as_bytes()
            )
            return document^.finish(root)
        else:
            var document = growing_document(self.memory)
            var root = document.make(
                ValueKind.null, 1, StaticString("").as_bytes()
            )
            return document^.finish(root)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue where conforms_to(Self.C, ValidatingCodec):
        context.visit()
        var selected = retain_context(context)
        self._validate(value, selected)

    def validate_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue where conforms_to(Self.C, ValidatingCodec):
        var selected: Optional[ParseContext] = None
        self._validate(value, selected)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self._validate(value, context)

    def validate_ref(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        var selected = retain_context(context)
        self.validate_callback_ref(value, selected)

    def validate_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            context.value().visit()
        self.validate_callback_ref(value, context)

    def _validate(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if not self.has_type_validator():
            raise SchemaIssue(SchemaIssueKind.missing_validator)
        if value:
            var selected = descended(context)
            self.element.validate_in_ref(value.value(), selected)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue where conforms_to(Self.C, WritingCodec):
        context.visit()
        if value:
            self.element.write(value.value(), output, context)
            return
        if context.policy.limits.bytes < 4:
            raise SchemaIssue(
                SchemaIssueKind.byte_limit, 0, context.policy.limits.bytes, 4
            )
        var start = len(output)
        try:
            output.extend(StaticString("null").as_bytes())
        except error:
            try:
                output.truncate(start)
            except:
                pass
            raise SchemaIssue.backing(error)

    def write_raw_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        self.write_into(value, writer)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        if not self.has_writer():
            raise SchemaIssue(SchemaIssueKind.unsupported_representation)
        if value:
            self.element.write_json_ref(value.value(), writer)
        else:
            writer.null()


def nullable[
    C: ReusablePureCodec & HasSchemaAst
](
    var element: C,
    output: PreparedJsonParserPool,
    memory: PreparedMemory,
    policy: ParsePolicy,
) raises SchemaIssue -> NullableCodec[C]:
    return NullableCodec[C](element^, memory, policy)


def json_nullable[
    C: ReusablePureCodec & HasSchemaAst
](
    var element: C, memory: PreparedMemory, policy: ParsePolicy
) raises SchemaIssue -> NullableCodec[C]:
    return NullableCodec[C](element^, memory, policy)


def json_prepared_nullable[
    C: ReusablePureCodec & HasSchemaAst
](
    var element: C,
    output: PreparedJsonParserPool,
    policy: ParsePolicy,
    memory: PreparedMemory,
) raises SchemaIssue -> NullableCodec[C, True]:
    return NullableCodec[C, True](element^, output, memory, policy)
