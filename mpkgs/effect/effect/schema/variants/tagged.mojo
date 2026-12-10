"""Typed tagged envelopes; selection never encodes to discover a branch."""
from ..codec import (
    RawPureCodec,
    ReusablePureCodec,
    ValidatingCodec,
    JsonWritingCodec,
    WritingCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec,
)
from ..ast import HasSchemaAst, SchemaAst, SchemaShape, SchemaProperty
from ..ast_text import SchemaText
from ...encoding.owned import EncodingBytes
from ..json import JsonValue, PreparedJsonParserPool, ValueKind, _equal
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ..validation import check_prepared_json, check_json_limits
from ..validation_pool import PreparedJsonValidationPool, physical_cause
from ..document import PreparedJsonDocument, admit_document, growing_document
from ..owned_writer import JsonWriter
from ..writer import PreparedJsonWriterPool, write_string, emit
from ...encoding.bytes import SharedPreparedBytes, PreparedBytes
from ...memory.buffer import PreparedValues
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError
from std.builtin.rebind import rebind, rebind_var


trait VariantProjection(Deinitable, Movable):
    """Borrowed typed projection rooted in the supplied container owner."""

    comptime Container: Movable & Deinitable
    comptime Payload: Movable & Deinitable

    def get[
        origin: ImmOrigin
    ](self, value: Pointer[Self.Container, origin]) -> Optional[
        Pointer[Self.Payload, origin]
    ]:
        ...

    def matches(self, value: Self.Container) -> Bool:
        return Bool(self.get(Pointer(to=value)))


def _clone(value: SchemaText) raises SchemaIssue -> SchemaText:
    try:
        return value.try_clone()
    except error:
        raise SchemaIssue.backing(error)


def _text(value: SchemaText) -> StringSpan[origin_of(value)]:
    return StringSpan(unsafe_from_utf8=value.as_span())


def _part(kind: Int, name: SchemaText) raises SchemaIssue -> IssueSegment:
    try:
        var segment = IssueSegment(kind=kind)
        if name._owner.isa[SharedPreparedBytes]():
            segment._text = name._owner[SharedPreparedBytes].try_clone()
        else:
            segment._ordinary = name._owner[
                SharedSlot[EncodingBytes]
            ].try_clone()
        return segment^
    except error:
        raise SchemaIssue.backing(error)


def _prefix(
    var issue: SchemaIssue,
    field: SchemaText,
    tag: SchemaText,
    memory: PreparedMemory,
) raises SchemaIssue -> SchemaIssue:
    var field_segment: IssueSegment
    var tag_segment: IssueSegment
    try:
        field_segment = _part(0, field)
        tag_segment = _part(2, tag)
    except refused:
        if physical_cause(issue):
            return issue^
        return refused^
    try:
        issue.prepend_owned(field_segment^, memory)
        issue.prepend_owned(tag_segment^, memory)
    except error:
        if physical_cause(issue):
            return issue^
        return SchemaIssue.backing(error)
    return issue^


def variant_issue(
    var issue: SchemaIssue, tag: SchemaText, memory: PreparedMemory
) -> SchemaIssue:
    var segment: IssueSegment
    try:
        segment = _part(2, tag)
    except refused:
        if physical_cause(issue):
            return issue^
        return refused^
    try:
        issue.prepend_owned(segment^, memory)
    except error:
        if physical_cause(issue):
            return issue^
        return SchemaIssue.backing(error)
    return issue^


trait EnumBranches(Deinitable, Movable):
    comptime Container: Movable & Deinitable
    comptime supports_validation: Bool
    comptime supports_writing: Bool
    comptime supports_unconfigured: Bool
    comptime supports_unconfigured_validation: Bool

    def try_clone(self) raises MemoryError -> Self:
        ...

    def count(self) -> Int:
        ...

    def has_tag(self, tag: Span[mut=False, UInt8, _]) -> Bool:
        ...

    def matches(self, value: Self.Container) -> Int:
        ...

    def matching(self, value: Self.Container) -> Tuple[Int, Int]:
        ...

    def has_validator(self) -> Bool:
        ...

    def has_writer(self) -> Bool:
        ...

    def decode(
        self,
        tag: Span[mut=False, UInt8, _],
        payload: JsonValue,
        mut context: ParseContext,
        content: SchemaText,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self.Container:
        ...

    def encode(
        self,
        value: Self.Container,
        mut context: ParseContext,
        content: SchemaText,
        memory: PreparedMemory,
        selected: Int,
    ) raises SchemaIssue -> Tuple[SchemaText, JsonValue]:
        ...

    def validate(
        self,
        value: Self.Container,
        mut context: ParseContext,
        memory: PreparedMemory,
        selected: Int,
    ) raises SchemaIssue:
        ...

    def decode_unconfigured(
        self,
        tag: Span[mut=False, UInt8, _],
        payload: JsonValue,
        content: SchemaText,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self.Container:
        ...

    def encode_unconfigured(
        self,
        value: Self.Container,
        content: SchemaText,
        memory: PreparedMemory,
        selected: Int,
    ) raises SchemaIssue -> Tuple[SchemaText, JsonValue]:
        ...

    def validate_unconfigured(
        self, value: Self.Container, memory: PreparedMemory, selected: Int
    ) raises SchemaIssue:
        ...

    def write(
        self,
        value: Self.Container,
        mut writer: JsonWriter,
        tag_field: SchemaText,
        content: SchemaText,
        selected: Int,
    ) raises SchemaIssue:
        ...

    def ast_children(
        self,
        mut children: PreparedValues[SchemaProperty],
        tag_field: SchemaText,
        content: SchemaText,
        policy: ParsePolicy,
        memory: PreparedMemory,
    ) raises SchemaIssue:
        ...


@fieldwise_init
struct EmptyVariants[T: Movable & Deinitable](EnumBranches):
    comptime Container = Self.T
    comptime supports_validation = True
    comptime supports_writing = True
    comptime supports_unconfigured = True
    comptime supports_unconfigured_validation = True

    def try_clone(self) raises MemoryError -> Self:
        return Self()

    def count(self) -> Int:
        return 0

    def has_tag(self, tag: Span[mut=False, UInt8, _]) -> Bool:
        return False

    def matches(self, value: Self.T) -> Int:
        return 0

    def matching(self, value: Self.T) -> Tuple[Int, Int]:
        return 0, -1

    def has_validator(self) -> Bool:
        return True

    def has_writer(self) -> Bool:
        return True

    def decode(
        self,
        tag: Span[mut=False, UInt8, _],
        payload: JsonValue,
        mut context: ParseContext,
        content: SchemaText,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self.T:
        raise SchemaIssue(SchemaIssueKind.invalid_tag)

    def encode(
        self,
        value: Self.T,
        mut context: ParseContext,
        content: SchemaText,
        memory: PreparedMemory,
        selected: Int,
    ) raises SchemaIssue -> Tuple[SchemaText, JsonValue]:
        raise SchemaIssue(SchemaIssueKind.invalid_tag)

    def validate(
        self,
        value: Self.T,
        mut context: ParseContext,
        memory: PreparedMemory,
        selected: Int,
    ) raises SchemaIssue:
        raise SchemaIssue(SchemaIssueKind.invalid_tag)

    def decode_unconfigured(
        self,
        tag: Span[mut=False, UInt8, _],
        payload: JsonValue,
        content: SchemaText,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self.T:
        raise SchemaIssue(SchemaIssueKind.invalid_tag)

    def encode_unconfigured(
        self,
        value: Self.T,
        content: SchemaText,
        memory: PreparedMemory,
        selected: Int,
    ) raises SchemaIssue -> Tuple[SchemaText, JsonValue]:
        raise SchemaIssue(SchemaIssueKind.invalid_tag)

    def validate_unconfigured(
        self, value: Self.T, memory: PreparedMemory, selected: Int
    ) raises SchemaIssue:
        raise SchemaIssue(SchemaIssueKind.invalid_tag)

    def write(
        self,
        value: Self.T,
        mut writer: JsonWriter,
        tag_field: SchemaText,
        content: SchemaText,
        selected: Int,
    ) raises SchemaIssue:
        raise SchemaIssue(SchemaIssueKind.invalid_tag)

    def ast_children(
        self,
        mut children: PreparedValues[SchemaProperty],
        tag_field: SchemaText,
        content: SchemaText,
        policy: ParsePolicy,
        memory: PreparedMemory,
    ) raises SchemaIssue:
        pass


@fieldwise_init
struct VariantBranch[
    Tail: EnumBranches,
    C: ReusablePureCodec & HasSchemaAst,
    Project: VariantProjection,
    Construct: def(var C.A) -> Tail.Container,
](EnumBranches):
    comptime Container = Self.Tail.Container
    comptime supports_validation = Self.Tail.supports_validation and conforms_to(
        Self.C, ValidatingCodec
    )
    comptime supports_writing = Self.Tail.supports_writing and conforms_to(
        Self.C, JsonWritingCodec
    )
    comptime supports_unconfigured = Self.Tail.supports_unconfigured and conforms_to(
        Self.C, UnconfiguredCodec
    )
    comptime supports_unconfigured_validation = Self.Tail.supports_unconfigured_validation and conforms_to(
        Self.C, UnconfiguredValidatingCodec
    )
    var tail: Self.Tail
    var tag: SchemaText
    var codec: Self.C
    var project: SharedSlot[Self.Project]
    var construct: SharedSlot[Self.Construct]

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.tail.try_clone(),
            self.tag.try_clone(),
            self.codec.try_clone(),
            self.project.try_clone(),
            self.construct.try_clone(),
        )

    def count(self) -> Int:
        return self.tail.count() + 1

    def has_tag(self, tag: Span[mut=False, UInt8, _]) -> Bool:
        return _equal(self.tag.as_span(), tag) or self.tail.has_tag(tag)

    def _payload[
        origin: ImmOrigin
    ](self, value: Pointer[Self.Container, origin]) -> Optional[
        Pointer[Self.C.A, origin]
    ]:
        comptime assert (
            Self.Project.Container == Self.Container
            and Self.Project.Payload == Self.C.A
        ), "projection must borrow this exact variant payload"
        var result = self.project.value().get(
            value.unsafe_bitcast[Self.Project.Container]()
        )
        if result:
            return result.value().unsafe_bitcast[Self.C.A]()
        return None

    def matches(self, value: Self.Container) -> Int:
        return self.tail.matches(value) + Int(
            Bool(self._payload(Pointer(to=value)))
        )

    def matching(self, value: Self.Container) -> Tuple[Int, Int]:
        var count, selected = self.tail.matching(value)
        if self._payload(Pointer(to=value)):
            return count + 1, self.tail.count()
        return count, selected

    def has_validator(self) -> Bool:
        return self.codec.has_type_validator() and self.tail.has_validator()

    def has_writer(self) -> Bool:
        return self.codec.has_writer() and self.tail.has_writer()

    def decode(
        self,
        tag: Span[mut=False, UInt8, _],
        payload: JsonValue,
        mut context: ParseContext,
        content: SchemaText,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self.Container:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "payload encoded type must be JSON"
        if not _equal(tag, self.tag.as_span()):
            return self.tail.decode(tag, payload, context, content, memory)
        var child = context.child(_part(0, content))
        try:
            return self.construct.value()(
                self.codec.decode(
                    Pointer(to=payload).unsafe_bitcast[Self.C.Encoded]()[],
                    child,
                )
            )
        except issue:
            raise _prefix(issue^, content, self.tag, memory)

    def encode(
        self,
        value: Self.Container,
        mut context: ParseContext,
        content: SchemaText,
        memory: PreparedMemory,
        selected: Int,
    ) raises SchemaIssue -> Tuple[SchemaText, JsonValue]:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "payload encoded type must be JSON"
        if selected != self.tail.count():
            return self.tail.encode(value, context, content, memory, selected)
        var child = context.child(_part(0, content))
        try:
            var projected = self._payload(Pointer(to=value))
            if not projected:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var encoded = self.codec.encode(projected.value()[], child)
            return _clone(self.tag), rebind_var[JsonValue](encoded^)
        except issue:
            raise _prefix(issue^, content, self.tag, memory)

    def validate(
        self,
        value: Self.Container,
        mut context: ParseContext,
        memory: PreparedMemory,
        selected: Int,
    ) raises SchemaIssue:
        if selected != self.tail.count():
            self.tail.validate(value, context, memory, selected)
            return
        var child = context.descend()
        try:
            var projected = self._payload(Pointer(to=value))
            if not projected:
                raise SchemaIssue(SchemaIssueKind.invalid_tag)
            self.codec.validate_ref(projected.value()[], child)
        except issue:
            raise variant_issue(issue^, self.tag, memory)

    def write(
        self,
        value: Self.Container,
        mut writer: JsonWriter,
        tag_field: SchemaText,
        content: SchemaText,
        selected: Int,
    ) raises SchemaIssue:
        if selected != self.tail.count():
            self.tail.write(value, writer, tag_field, content, selected)
            return
        writer.begin_object()
        writer.property(_text(tag_field))
        writer.string(_text(self.tag))
        writer.property(_text(content))
        var projected = self._payload(Pointer(to=value))
        if not projected:
            raise SchemaIssue(SchemaIssueKind.invalid_tag)
        self.codec.write_json_ref(projected.value()[], writer)
        writer.end_object()

    def decode_unconfigured(
        self,
        tag: Span[mut=False, UInt8, _],
        payload: JsonValue,
        content: SchemaText,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self.Container:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "payload encoded type must be JSON"
        if not _equal(tag, self.tag.as_span()):
            return self.tail.decode_unconfigured(tag, payload, content, memory)
        var context: Optional[ParseContext] = None
        try:
            return self.construct.value()(
                self.codec.decode_in_ref(
                    Pointer(to=payload).unsafe_bitcast[Self.C.Encoded]()[],
                    context,
                )
            )
        except issue:
            raise _prefix(issue^, content, self.tag, memory)

    def encode_unconfigured(
        self,
        value: Self.Container,
        content: SchemaText,
        memory: PreparedMemory,
        selected: Int,
    ) raises SchemaIssue -> Tuple[SchemaText, JsonValue]:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "payload encoded type must be JSON"
        if selected != self.tail.count():
            return self.tail.encode_unconfigured(
                value, content, memory, selected
            )
        var projected = self._payload(Pointer(to=value))
        if not projected:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var context: Optional[ParseContext] = None
        try:
            var encoded = self.codec.encode_in_ref(projected.value()[], context)
            return _clone(self.tag), rebind_var[JsonValue](encoded^)
        except issue:
            raise _prefix(issue^, content, self.tag, memory)

    def validate_unconfigured(
        self, value: Self.Container, memory: PreparedMemory, selected: Int
    ) raises SchemaIssue:
        if selected != self.tail.count():
            self.tail.validate_unconfigured(value, memory, selected)
            return
        var projected = self._payload(Pointer(to=value))
        if not projected:
            raise SchemaIssue(SchemaIssueKind.invalid_tag)
        var context: Optional[ParseContext] = None
        try:
            self.codec.validate_in_ref(projected.value()[], context)
        except issue:
            raise variant_issue(issue^, self.tag, memory)

    def ast_children(
        self,
        mut children: PreparedValues[SchemaProperty],
        tag_field: SchemaText,
        content: SchemaText,
        policy: ParsePolicy,
        memory: PreparedMemory,
    ) raises SchemaIssue:
        self.tail.ast_children(children, tag_field, content, policy, memory)
        var object_schema = variant_ast(
            self.tag, self.codec.ast(), tag_field, content, policy, memory
        )
        try:
            children.append(SchemaProperty.child(object_schema^))
        except error:
            raise SchemaIssue.backing(error)


def variant_ast(
    tag: SchemaText,
    payload: SchemaAst,
    tag_field: SchemaText,
    content: SchemaText,
    policy: ParsePolicy,
    memory: PreparedMemory,
) raises SchemaIssue -> SchemaAst:
    var document = growing_document(memory)
    var index = document.make(ValueKind.string, 1, tag.as_span())
    var literal = document^.finish(index)
    var tag_schema = SchemaAst.new(SchemaShape.literal(literal), memory)
    var payload_schema: SchemaAst
    var fields: PreparedValues[SchemaProperty]
    try:
        payload_schema = payload.try_clone()
        fields = PreparedValues[SchemaProperty](memory, 2)
    except error:
        raise SchemaIssue.backing(error)
    var tag_property = SchemaProperty.named(
        _clone(tag_field), tag_schema^, True, None
    )
    var content_property = SchemaProperty.named(
        _clone(content), payload_schema^, True, None
    )
    try:
        fields.append(tag_property^)
        fields.append(content_property^)
    except error:
        raise SchemaIssue.backing(error)
    return SchemaAst.new(
        SchemaShape.object(fields^, policy.unknown_fields), memory
    )


struct TaggedEnumCodec[Branches: EnumBranches](
    HasSchemaAst,
    JsonWritingCodec where Branches.supports_writing,
    RawPureCodec,
    UnconfiguredCodec where Branches.supports_unconfigured,
    UnconfiguredValidatingCodec where (
        Branches.supports_unconfigured_validation
        and Branches.supports_unconfigured
        and Branches.supports_validation
    ),
    ValidatingCodec where Branches.supports_validation,
):
    comptime A = Self.Branches.Container
    comptime Encoded = JsonValue
    var branches: Self.Branches
    var tag_field: SchemaText
    var content_field: SchemaText
    var policy: ParsePolicy
    var memory: PreparedMemory
    var parser: Optional[PreparedJsonParserPool]
    var validation: Optional[PreparedJsonValidationPool]
    var _ast: SchemaAst

    def __init__(
        out self,
        *,
        var branches: Self.Branches,
        var tag_field: SchemaText,
        var content_field: SchemaText,
        policy: ParsePolicy,
        var memory: PreparedMemory,
        var parser: Optional[PreparedJsonParserPool],
        var validation: Optional[PreparedJsonValidationPool],
        var ast: SchemaAst,
    ):
        self.branches = branches^
        self.tag_field = tag_field^
        self.content_field = content_field^
        self.policy = policy
        self.memory = memory^
        self.parser = parser^
        self.validation = validation^
        self._ast = ast^

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def try_clone(self) raises MemoryError -> Self:
        var validation: Optional[PreparedJsonValidationPool] = None
        if self.validation:
            validation = self.validation.value().try_clone()
        var parser: Optional[PreparedJsonParserPool] = None
        if self.parser:
            parser = self.parser.value().try_clone()
        return Self(
            branches=self.branches.try_clone(),
            tag_field=self.tag_field.try_clone(),
            content_field=self.content_field.try_clone(),
            policy=self.policy,
            memory=self.memory.try_clone(),
            parser=parser^,
            validation=validation^,
            ast=self._ast.try_clone(),
        )

    def _output(
        self, policy: ParsePolicy
    ) raises SchemaIssue -> PreparedJsonDocument:
        if self.validation:
            if not self.parser:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            return admit_document(self.parser.value(), policy)
        return growing_document(self.memory)

    def _check(
        self, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue:
        if self.validation:
            self.validation.value().check_parse_limits(input, context.policy)
        check_prepared_json(input, context)

    def decode_callback_ref(
        self, value: Self.Encoded, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        if context:
            return self._decode_context(value, context.value())
        return self.decode_unconfigured(value)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.Encoded:
        if context:
            return self._encode_context(value, context.value())
        return self.encode_unconfigured(value)

    def has_validator(self) -> Bool:
        return self.branches.has_validator()

    def has_type_validator(self) -> Bool:
        return self.branches.has_validator()

    def has_writer(self) -> Bool:
        return self.branches.has_writer()

    def _select(self, value: Self.A) raises SchemaIssue -> Int:
        var count, selected = self.branches.matching(value)
        if count == 0:
            raise SchemaIssue(SchemaIssueKind.invalid_tag)
        if count != 1:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return selected

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self._decode_context(value, context)

    def _decode_context(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        self._check(value, context)
        var tag, payload = self._envelope(value)
        return self.branches.decode(
            tag.text(), payload, context, self.content_field, self.memory
        )

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A:
        if self.validation:
            self.validation.value().check_parse_limits(value, self.policy)
        else:
            check_json_limits(value, self.policy)
        var tag, payload = self._envelope(value)
        return self.branches.decode_unconfigured(
            tag.text(), payload, self.content_field, self.memory
        )

    def _envelope(
        self, value: JsonValue
    ) raises SchemaIssue -> Tuple[JsonValue, JsonValue]:
        if value.kind() != ValueKind.object:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.object, value.kind()
            )
        if self.policy.unknown_fields.rejects:
            var cursor = value.view().first_child()
            while cursor:
                var field = cursor.value()
                var field_name = field.member_name()
                if not _equal(
                    field_name, self.tag_field.as_span()
                ) and not _equal(field_name, self.content_field.as_span()):
                    var issue = SchemaIssue(SchemaIssueKind.unknown_field)
                    try:
                        issue.detail = IssueSegment.owned_field(
                            field_name, self.memory
                        )
                    except error:
                        raise SchemaIssue.backing(error)
                    raise issue^
                cursor = field.next_sibling()
        var discriminator = value.field(self.tag_field.as_span())
        if not discriminator:
            var issue = SchemaIssue(SchemaIssueKind.missing_field)
            issue.detail = _part(0, self.tag_field)
            raise issue^
        if discriminator.value().kind() != ValueKind.string:
            var issue = SchemaIssue(
                SchemaIssueKind.type_mismatch,
                0,
                ValueKind.string,
                discriminator.value().kind(),
            )
            var segment = _part(0, self.tag_field)
            try:
                issue.prepend_owned(segment^, self.memory)
            except error:
                raise SchemaIssue.backing(error)
            raise issue^
        if not self.branches.has_tag(discriminator.value().text()):
            var issue = SchemaIssue(SchemaIssueKind.invalid_tag)
            var segment = _part(0, self.tag_field)
            try:
                issue.prepend_owned(segment^, self.memory)
            except error:
                raise SchemaIssue.backing(error)
            raise issue^
        var payload = value.field(self.content_field.as_span())
        if not payload:
            var issue = SchemaIssue(SchemaIssueKind.missing_field)
            issue.detail = _part(0, self.content_field)
            raise issue^
        return discriminator.take(), payload.take()

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self._encode_context(value, context)

    def _encode_context(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        var selected: Int
        var document: PreparedJsonDocument
        if self.validation:
            document = self._output(context.policy)
            selected = self._select(value)
        else:
            selected = self._select(value)
            document = self._output(context.policy)
        var tag, payload = self.branches.encode(
            value, context, self.content_field, self.memory, selected
        )
        var root = document.make(
            ValueKind.object, 1, Span[mut=False, UInt8, ImmStaticOrigin]()
        )
        var discriminator = document.make(ValueKind.string, 2, tag.as_span())
        document.append(root, discriminator, self.tag_field.as_span())
        var content = document.copy_value(payload, 2)
        document.append(root, content, self.content_field.as_span())
        var encoded = document^.finish(root)
        self._check(encoded, context)
        return encoded^

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        self._validate_context(value, context)

    def _validate_context(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        if not self.has_validator():
            raise SchemaIssue(SchemaIssueKind.missing_validator)
        var selected = self._select(value)
        self.branches.validate(value, context, self.memory, selected)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            self._validate_context(value, context.value())
        else:
            self.validate_unconfigured(value)

    def validate_ref(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        self.validate(value, context)

    def validate_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            self.validate(value, context.value())
        else:
            self.validate_unconfigured(value)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        var selected: Int
        var document: PreparedJsonDocument
        if self.validation:
            document = self._output(self.policy)
            selected = self._select(value)
        else:
            selected = self._select(value)
            document = self._output(self.policy)
        var tag, payload = self.branches.encode_unconfigured(
            value, self.content_field, self.memory, selected
        )
        var root = document.make(
            ValueKind.object, 1, Span[mut=False, UInt8, ImmStaticOrigin]()
        )
        var discriminator = document.make(ValueKind.string, 2, tag.as_span())
        document.append(root, discriminator, self.tag_field.as_span())
        var content = document.copy_value(payload, 2)
        document.append(root, content, self.content_field.as_span())
        var encoded = document^.finish(root)
        if self.validation:
            self.validation.value().check_parse_limits(encoded, self.policy)
        else:
            check_json_limits(encoded, self.policy)
        return encoded^

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        if not self.has_validator():
            raise SchemaIssue(SchemaIssueKind.missing_validator)
        var selected = self._select(value)
        self.branches.validate_unconfigured(value, self.memory, selected)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        if not self.has_writer():
            raise SchemaIssue(SchemaIssueKind.unsupported_representation)
        var selected = self._select(value)
        self.branches.write(
            value, writer, self.tag_field, self.content_field, selected
        )

    def write_json_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        if not self.has_writer():
            raise SchemaIssue(SchemaIssueKind.unsupported_representation)
        var boundary = writer.boundary()
        try:
            self.write_into(value, writer)
            writer.complete_value(boundary)
        except issue:
            writer.poison()
            raise issue^

    def write_raw_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        self.write_into(value, writer)


@fieldwise_init
struct TypedTaggedEnumBuilder[Branches: EnumBranches](Movable):
    """Builder whose branch composition is carried in its compile-time type."""

    var branches: Self.Branches
    var tag_field: SchemaText
    var content_field: SchemaText
    var memory: PreparedMemory
    var parser: Optional[PreparedJsonParserPool]
    var validation: Optional[PreparedJsonValidationPool]

    def variant[
        C: ReusablePureCodec & HasSchemaAst,
        Project: VariantProjection,
        Construct: def(var C.A) -> Self.Branches.Container,
    ](
        deinit self,
        var tag: SchemaText,
        var codec: C,
        var project: Project,
        var construct: Construct,
    ) raises SchemaIssue -> TypedTaggedEnumBuilder[
        VariantBranch[Self.Branches, C, Project, Construct]
    ]:
        comptime assert (
            C.Encoded == JsonValue
        ), "tagged payload must encode JSON"
        comptime assert (
            Project.Container == Self.Branches.Container
            and Project.Payload == C.A
        ), "variant projection must borrow the exact payload"
        if len(tag.as_span()) == 0 or self.branches.has_tag(tag.as_span()):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        try:
            var projection = (
                self.memory.reserve[Project]().initialize(project^).share()
            )
            var constructor = (
                self.memory.reserve[Construct]().initialize(construct^).share()
            )
            return TypedTaggedEnumBuilder(
                VariantBranch(
                    self.branches^, tag^, codec^, projection^, constructor^
                ),
                self.tag_field^,
                self.content_field^,
                self.memory^,
                self.parser^,
                self.validation^,
            )
        except error:
            raise SchemaIssue.backing(error)

    def finish(
        deinit self, policy: ParsePolicy
    ) raises SchemaIssue -> TaggedEnumCodec[Self.Branches]:
        if (
            len(self.tag_field.as_span()) == 0
            or len(self.content_field.as_span()) == 0
            or _equal(self.tag_field.as_span(), self.content_field.as_span())
            or self.branches.count() == 0
        ):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var children: PreparedValues[SchemaProperty]
        try:
            children = PreparedValues[SchemaProperty](
                self.memory, self.branches.count()
            )
        except error:
            raise SchemaIssue.backing(error)
        self.branches.ast_children(
            children, self.tag_field, self.content_field, policy, self.memory
        )
        var ast = SchemaAst.new(SchemaShape.union(children^), self.memory)
        ast = ast.annotate_named(
            "discriminant", _text(self.tag_field), self.memory
        )
        # Metadata identity is retained independently of application payloads.
        return TaggedEnumCodec(
            branches=self.branches^,
            tag_field=self.tag_field^,
            content_field=self.content_field^,
            policy=policy,
            memory=self.memory^,
            parser=self.parser^,
            validation=self.validation^,
            ast=ast^,
        )


def tagged_enum[
    T: Movable & Deinitable
](
    var tag_field: SchemaText,
    var content_field: SchemaText,
    memory: PreparedMemory,
    parser: PreparedJsonParserPool,
    validation: Optional[PreparedJsonValidationPool] = None,
) raises MemoryError -> TypedTaggedEnumBuilder[EmptyVariants[T]]:
    var selected: Optional[PreparedJsonValidationPool] = None
    if validation:
        selected = validation.value().try_clone()
    return TypedTaggedEnumBuilder(
        EmptyVariants[T](),
        tag_field^,
        content_field^,
        memory.try_clone(),
        parser.try_clone(),
        selected^,
    )


comptime PreparedTypedTaggedEnumBuilder[
    Branches: EnumBranches
] = TypedTaggedEnumBuilder[Branches]

# Compatibility names for direct users of the typed-branch module.
comptime TaggedEnumBuilder[Branches: EnumBranches] = TypedTaggedEnumBuilder[
    Branches
]
comptime PreparedTaggedEnumBuilder[
    Branches: EnumBranches
] = PreparedTypedTaggedEnumBuilder[Branches]


def tagged_enum[
    T: Movable & Deinitable
](
    var tag_field: SchemaText,
    var content_field: SchemaText,
    memory: PreparedMemory,
) raises MemoryError -> TypedTaggedEnumBuilder[EmptyVariants[T]]:
    return TypedTaggedEnumBuilder(
        EmptyVariants[T](),
        tag_field^,
        content_field^,
        memory.try_clone(),
        None,
        None,
    )
