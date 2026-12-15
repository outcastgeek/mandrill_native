"""Heterogeneous pairs preserve independent callbacks, witnesses and output roles."""
from ..codec import (
    RawPureCodec,
    ReusablePureCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec,
    ValidatingCodec,
    WritingCodec,
    JsonWritingCodec,
)
from ..ast import HasSchemaAst, SchemaAst, SchemaShape, SchemaProperty
from ..json import JsonValue, PreparedJsonParserPool, ValueKind
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ..writer import emit
from ..document import PreparedJsonDocument, admit_document, growing_document
from ..owned_writer import JsonWriter
from ...encoding.bytes import PreparedBytes
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues
from .array import at_index
from ._context import retain_context, child_at, json_policy
from std.builtin.rebind import rebind_var, rebind


struct JsonTuple2Codec[
    L: ReusablePureCodec & HasSchemaAst,
    R: ReusablePureCodec & HasSchemaAst,
    managed: Bool = False,
](
    HasSchemaAst,
    JsonWritingCodec where conforms_to(L, JsonWritingCodec) and conforms_to(
        R, JsonWritingCodec
    ),
    RawPureCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec where conforms_to(
        L, ValidatingCodec
    ) and conforms_to(R, ValidatingCodec),
    WritingCodec where conforms_to(L, WritingCodec) and conforms_to(
        R, WritingCodec
    ),
):
    comptime A = Tuple[Self.L.A, Self.R.A]
    comptime Encoded = JsonValue
    var first: Self.L
    var second: Self.R
    var output: Optional[PreparedJsonParserPool]
    var memory: PreparedMemory
    var policy: ParsePolicy
    var _ast: SchemaAst

    @staticmethod
    def check_roles():
        comptime assert (
            Self.L.Encoded == JsonValue and Self.R.Encoded == JsonValue
        ), "JSON pair child encodings must be JsonValue"

    def __init__(
        out self,
        var first: Self.L,
        var second: Self.R,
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
        self = Self._new(first^, second^, selected^, memory, policy)

    def __init__(
        out self,
        var first: Self.L,
        var second: Self.R,
        memory: PreparedMemory,
        policy: ParsePolicy,
    ) raises SchemaIssue:
        comptime assert (
            not Self.managed
        ), "prepared pair requires selected output documents"
        self = Self._new(first^, second^, None, memory, policy)

    @staticmethod
    def _new(
        var first: Self.L,
        var second: Self.R,
        var output: Optional[PreparedJsonParserPool],
        memory: PreparedMemory,
        policy: ParsePolicy,
    ) raises SchemaIssue -> Self:
        Self.check_roles()
        var children: PreparedValues[SchemaProperty]
        var selected: PreparedMemory
        try:
            children = PreparedValues[SchemaProperty](memory, 2)
            children.append(SchemaProperty.child(first.ast().try_clone()))
            children.append(SchemaProperty.child(second.ast().try_clone()))
            selected = memory.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        var ast = SchemaAst.new(SchemaShape.tuple(children^), memory)
        return Self(
            first=first^,
            second=second^,
            output=output^,
            memory=selected^,
            policy=policy,
            ast=ast^,
        )

    def __init__(
        out self,
        *,
        var first: Self.L,
        var second: Self.R,
        var output: Optional[PreparedJsonParserPool],
        var memory: PreparedMemory,
        policy: ParsePolicy,
        var ast: SchemaAst,
    ):
        Self.check_roles()
        self.first = first^
        self.second = second^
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
            first=self.first.try_clone(),
            second=self.second.try_clone(),
            output=output^,
            memory=self.memory.try_clone(),
            policy=self.policy,
            ast=self._ast.try_clone(),
        )

    def has_type_validator(self) -> Bool:
        return (
            self.first.has_type_validator() and self.second.has_type_validator()
        )

    def has_writer(self) -> Bool:
        return self.first.has_writer() and self.second.has_writer()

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
        var kind = value.kind()
        if kind != ValueKind.array:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.array, kind
            )
        if value.count() != 2:
            raise SchemaIssue(
                SchemaIssueKind.length_mismatch, 0, 2, value.count()
            )
        var left: Self.L.A
        var right: Self.R.A
        var view = value.view()
        var second_view: Optional[type_of(view)] = None
        var selected = child_at(context, 0)
        try:
            var first_view = view.first_child()
            if not first_view:
                raise SchemaIssue(SchemaIssueKind.collection_limit, 0, 2, 0)
            second_view = first_view.value().next_sibling()
            var input = value._materialize(first_view.value())
            left = self.first.decode_in_ref(
                rebind[Self.L.Encoded](input), selected
            )
        except issue:
            raise at_index(issue^, 0, self.memory, context)
        var second_context = child_at(context, 1)
        try:
            if not second_view:
                raise SchemaIssue(SchemaIssueKind.collection_limit, 0, 2, 1)
            var input = value._materialize(second_view.value())
            right = self.second.decode_in_ref(
                rebind[Self.R.Encoded](input), second_context
            )
        except issue:
            raise at_index(issue^, 1, self.memory, context)
        return (left^, right^)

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
        var document: Optional[PreparedJsonDocument] = None
        var root = -1
        comptime if Self.managed:
            document = admit_document(
                self.output.value(), json_policy(context, self.policy)
            )
            root = document.value().make(
                ValueKind.array, 1, StaticString("").as_bytes()
            )
            document.value().preflight_array(root, 2)
        var left: JsonValue
        var right: JsonValue
        var selected = child_at(context, 0)
        try:
            left = rebind_var[JsonValue](
                self.first.encode_in_ref(value[0], selected)
            )
        except issue:
            raise at_index(issue^, 0, self.memory, context)
        comptime if Self.managed:
            var child = document.value().copy_value(left, 2)
            document.value().append(root, child, StaticString("").as_bytes())
            document.value().preflight_array(root, 1)
        var second_context = child_at(context, 1)
        try:
            right = rebind_var[JsonValue](
                self.second.encode_in_ref(value[1], second_context)
            )
        except issue:
            raise at_index(issue^, 1, self.memory, context)
        comptime if not Self.managed:
            document = growing_document(self.memory)
            root = document.value().make(
                ValueKind.array, 1, StaticString("").as_bytes()
            )
            var child = document.value().copy_value(left, 2)
            document.value().append(root, child, StaticString("").as_bytes())
        var child = document.value().copy_value(right, 2)
        document.value().append(root, child, StaticString("").as_bytes())
        return document.take().finish(root)

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue where conforms_to(
        Self.L, ValidatingCodec
    ) and conforms_to(Self.R, ValidatingCodec):
        context.visit()
        var selected = retain_context(context)
        self._validate(value, selected)

    def validate_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue where conforms_to(
        Self.L, ValidatingCodec
    ) and conforms_to(Self.R, ValidatingCodec):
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
        var selected = child_at(context, 0)
        try:
            self.first.validate_in_ref(value[0], selected)
        except issue:
            raise at_index(issue^, 0, self.memory, context)
        var second_context = child_at(context, 1)
        try:
            self.second.validate_in_ref(value[1], second_context)
        except issue:
            raise at_index(issue^, 1, self.memory, context)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue where conforms_to(
        Self.L, WritingCodec
    ) and conforms_to(Self.R, WritingCodec):
        context.visit()
        var start = len(output)
        try:
            emit(output, UInt8(91))
            try:
                var selected = context.child(IssueSegment.index(0))
                self.first.write(value[0], output, selected)
            except issue:
                raise at_index(issue^, 0, self.memory, context)
            emit(output, UInt8(44))
            try:
                var selected = context.child(IssueSegment.index(1))
                self.second.write(value[1], output, selected)
            except issue:
                raise at_index(issue^, 1, self.memory, context)
            emit(output, UInt8(93))
        except issue:
            try:
                output.truncate(start)
            except:
                pass
            output.clear_write_error()
            raise issue^

    def write_raw_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        self.write_into(value, writer)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        if not self.has_writer():
            raise SchemaIssue(SchemaIssueKind.unsupported_representation)
        writer.begin_array()
        try:
            self.first.write_json_ref(value[0], writer)
        except issue:
            raise writer.issue_at(issue^, IssueSegment.index(0))
        try:
            self.second.write_json_ref(value[1], writer)
        except issue:
            raise writer.issue_at(issue^, IssueSegment.index(1))
        writer.end_array()


def json_tuple2[
    L: ReusablePureCodec & HasSchemaAst, R: ReusablePureCodec & HasSchemaAst
](
    var first: L,
    var second: R,
    output: PreparedJsonParserPool,
    memory: PreparedMemory,
    policy: ParsePolicy,
) raises SchemaIssue -> JsonTuple2Codec[L, R]:
    return JsonTuple2Codec[L, R](first^, second^, memory, policy)


def json_tuple2[
    L: ReusablePureCodec & HasSchemaAst, R: ReusablePureCodec & HasSchemaAst
](
    var first: L,
    var second: R,
    memory: PreparedMemory,
    policy: ParsePolicy,
) raises SchemaIssue -> JsonTuple2Codec[L, R]:
    return JsonTuple2Codec[L, R](first^, second^, memory, policy)


def json_prepared_tuple2[
    L: ReusablePureCodec & HasSchemaAst, R: ReusablePureCodec & HasSchemaAst
](
    var first: L,
    var second: R,
    output: PreparedJsonParserPool,
    policy: ParsePolicy,
    memory: PreparedMemory,
) raises SchemaIssue -> JsonTuple2Codec[L, R, True]:
    return JsonTuple2Codec[L, R, True](first^, second^, output, memory, policy)
