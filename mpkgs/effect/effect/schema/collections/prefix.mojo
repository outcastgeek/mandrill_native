"""Typed positional prefix/rest descriptions with trailing-absence ownership."""
from ..codec import (
    RawPureCodec,
    ReusablePureCodec,
    ValidatingCodec,
    WritingCodec,
    JsonWritingCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec,
)
from ..owned_writer import JsonWriter
from ..ast import HasSchemaAst, SchemaAst, SchemaShape
from ..json import JsonValue, PreparedJsonParserPool, ValueKind
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind, SchemaResource, IssueSegment
from ..document import PreparedJsonDocument, admit_document, growing_document
from ..validation import check_prepared_json, check_json_limits
from ..validation_pool import PreparedJsonValidationPool
from ._context import child_at, retain_context
from ..writer import emit
from ...encoding.bytes import PreparedBytes
from ...encoding.owned import EncodingBytes
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...memory.buffer import PreparedValues
from .array import ArrayTarget, at_index
from std.builtin.rebind import rebind_var, rebind


trait PrefixCodecs(Deinitable, Movable):
    @staticmethod
    def check_roles():
        pass

    comptime A: Movable & Deinitable
    comptime supports_validation: Bool
    comptime supports_writing: Bool
    comptime supports_json_writing: Bool

    def has_validator(self) -> Bool:
        ...

    def has_writer(self) -> Bool:
        ...

    def try_clone(self) raises MemoryError -> Self:
        ...

    def count(self) -> Int:
        ...

    def required(self, index: Int) -> Bool:
        ...

    def decode_at(
        self, index: Int, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        ...

    def encode_at(
        self, index: Int, input: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        ...

    def validate_at(
        self, index: Int, input: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        ...

    def write_at(
        self,
        index: Int,
        input: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        ...

    def write_json_at(
        self, index: Int, input: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        ...

    def decode_optional(
        self, index: Int, input: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        if context:
            return self.decode_at(index, input, context.value())
        raise SchemaIssue(SchemaIssueKind.unsupported_representation)

    def encode_optional(
        self, index: Int, input: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        if context:
            return self.encode_at(index, input, context.value())
        raise SchemaIssue(SchemaIssueKind.unsupported_representation)

    def validate_optional(
        self, index: Int, input: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            self.validate_at(index, input, context.value())
            return
        raise SchemaIssue(SchemaIssueKind.missing_validator)


@fieldwise_init
struct PrefixEnd[T: Movable & Deinitable](PrefixCodecs):
    comptime A = Self.T
    comptime supports_validation = True
    comptime supports_writing = True
    comptime supports_json_writing = True

    def has_validator(self) -> Bool:
        return True

    def has_writer(self) -> Bool:
        return True

    def try_clone(self) raises MemoryError -> Self:
        return Self()

    def count(self) -> Int:
        return 0

    def required(self, index: Int) -> Bool:
        return False

    def decode_at(
        self, index: Int, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def encode_at(
        self, index: Int, input: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def validate_at(
        self, index: Int, input: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def write_at(
        self,
        index: Int,
        input: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def write_json_at(
        self, index: Int, input: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)


@fieldwise_init
struct PrefixCons[C: ReusablePureCodec, Tail: PrefixCodecs](PrefixCodecs):
    comptime A = Self.C.A
    comptime supports_validation = conforms_to(
        Self.C, ValidatingCodec
    ) and Self.Tail.supports_validation
    comptime supports_writing = conforms_to(
        Self.C, WritingCodec
    ) and Self.Tail.supports_writing
    comptime supports_json_writing = conforms_to(
        Self.C, JsonWritingCodec
    ) and Self.Tail.supports_json_writing
    var codec: Self.C
    var is_required: Bool
    var tail: Self.Tail

    @staticmethod
    def check_roles():
        comptime assert (
            Self.C.Encoded == JsonValue and Self.Tail.A == Self.C.A
        ), "prefix children must share A and JSON encoding"
        Self.Tail.check_roles()

    def has_validator(self) -> Bool:
        return self.codec.has_type_validator() and self.tail.has_validator()

    def has_writer(self) -> Bool:
        return self.codec.has_writer() and self.tail.has_writer()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.codec.try_clone(), self.is_required, self.tail.try_clone()
        )

    def count(self) -> Int:
        return 1 + self.tail.count()

    def required(self, index: Int) -> Bool:
        return self.is_required if index == 0 else self.tail.required(index - 1)

    def decode_at(
        self, index: Int, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        Self.check_roles()
        comptime assert (
            Self.C.Encoded == JsonValue and Self.Tail.A == Self.C.A
        ), "prefix children must share A and JSON encoding"
        if index == 0:
            var selected: Self.C.Encoded
            try:
                selected = rebind_var[Self.C.Encoded](input.try_clone())
            except error:
                raise SchemaIssue.backing(error)
            return self.codec.decode(selected, context)
        return rebind_var[Self.A](
            self.tail.decode_at(index - 1, input, context)
        )

    def encode_at(
        self, index: Int, input: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        Self.check_roles()
        if index == 0:
            return rebind_var[JsonValue](self.codec.encode(input, context))
        return self.tail.encode_at(
            index - 1, rebind[Self.Tail.A](input), context
        )

    def validate_at(
        self, index: Int, input: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        comptime if conforms_to(Self.C, ValidatingCodec):
            if index == 0:
                self.codec.validate(input, context)
                return
        else:
            if index == 0:
                raise SchemaIssue(SchemaIssueKind.missing_validator)
        self.tail.validate_at(index - 1, rebind[Self.Tail.A](input), context)

    def write_at(
        self,
        index: Int,
        input: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        comptime if conforms_to(Self.C, WritingCodec):
            if index == 0:
                self.codec.write(input, output, context)
                return
        else:
            if index == 0:
                raise SchemaIssue(SchemaIssueKind.missing_writer)
        self.tail.write_at(
            index - 1, rebind[Self.Tail.A](input), output, context
        )

    def write_json_at(
        self, index: Int, input: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        comptime if conforms_to(Self.C, JsonWritingCodec):
            if index == 0:
                self.codec.write_json_ref(input, writer)
                return
        else:
            if index == 0:
                raise SchemaIssue(SchemaIssueKind.missing_writer)
        self.tail.write_json_at(index - 1, rebind[Self.Tail.A](input), writer)

    def decode_optional(
        self, index: Int, input: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        Self.check_roles()
        if index == 0:
            var selected: Self.C.Encoded
            try:
                selected = rebind_var[Self.C.Encoded](input.try_clone())
            except error:
                raise SchemaIssue.backing(error)
            return self.codec.decode_in_ref(selected, context)
        return rebind_var[Self.A](
            self.tail.decode_optional(index - 1, input, context)
        )

    def encode_optional(
        self, index: Int, input: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        Self.check_roles()
        if index == 0:
            return rebind_var[JsonValue](
                self.codec.encode_in_ref(input, context)
            )
        return self.tail.encode_optional(
            index - 1, rebind[Self.Tail.A](input), context
        )

    def validate_optional(
        self, index: Int, input: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if index == 0:
            self.codec.validate_in_ref(input, context)
            return
        self.tail.validate_optional(
            index - 1, rebind[Self.Tail.A](input), context
        )


@fieldwise_init
struct _PrefixValue[P: Movable & Deinitable, R: Movable & Deinitable](Movable):
    var prefix: Self.P
    var rest: Self.R


def required_issue(index: Int, memory: PreparedMemory) -> SchemaIssue:
    var issue = SchemaIssue(SchemaIssueKind.constraint)
    issue.detail = IssueSegment.field("requiredPrefix")
    try:
        var operand = EncodingBytes(memory)
        operand.write(index)
        operand.check_write()
        issue.operand = IssueSegment.owned_field(operand.as_slice(), memory)
    except error:
        return SchemaIssue.backing(error)
    return issue^


def additional_issue() -> SchemaIssue:
    var issue = SchemaIssue(SchemaIssueKind.constraint)
    issue.detail = IssueSegment.field("additionalItems")
    issue.operand = IssueSegment.field("false")
    return issue^


struct JsonPrefixCodec[
    P: PrefixCodecs,
    R: ReusablePureCodec,
    PT: ArrayTarget,
    RT: ArrayTarget,
    has_rest: Bool,
](
    HasSchemaAst,
    JsonWritingCodec where P.supports_json_writing and (
        not has_rest or conforms_to(R, JsonWritingCodec)
    ),
    RawPureCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec where P.supports_validation and (
        not has_rest or conforms_to(R, ValidatingCodec)
    ),
    WritingCodec where P.supports_writing and (
        not has_rest or conforms_to(R, WritingCodec)
    ),
):
    comptime A = _PrefixValue[Self.PT.A, Self.RT.A]
    comptime Encoded = JsonValue
    var prefix: Self.P
    var rest: Optional[Self.R]
    var prefix_arrays: Self.PT
    var rest_arrays: Self.RT
    var output: Optional[PreparedJsonParserPool]
    var memory: PreparedMemory
    var policy: ParsePolicy
    var validation: Optional[PreparedJsonValidationPool]
    var required_operands: Optional[SharedSlot[PreparedValues[IssueSegment]]]
    var _ast: SchemaAst

    def __init__(
        out self,
        var prefix: Self.P,
        var rest: Optional[Self.R],
        var prefix_arrays: Self.PT,
        var rest_arrays: Self.RT,
        output: PreparedJsonParserPool,
        memory: PreparedMemory,
        policy: ParsePolicy,
        var validation: Optional[PreparedJsonValidationPool] = None,
    ) raises SchemaIssue:
        var selected: Optional[PreparedJsonParserPool] = None
        comptime if Self.PT.prepared or Self.RT.prepared:
            try:
                selected = output.try_clone()
            except error:
                raise SchemaIssue.backing(error)
        self = Self._new(
            prefix^,
            rest^,
            prefix_arrays^,
            rest_arrays^,
            selected^,
            memory,
            policy,
            validation^,
        )

    def __init__(
        out self,
        var prefix: Self.P,
        var rest: Optional[Self.R],
        var prefix_arrays: Self.PT,
        var rest_arrays: Self.RT,
        memory: PreparedMemory,
        policy: ParsePolicy,
    ) raises SchemaIssue:
        comptime assert (
            not Self.PT.prepared and not Self.RT.prepared
        ), "prepared prefix requires output storage"
        self = Self._new(
            prefix^,
            rest^,
            prefix_arrays^,
            rest_arrays^,
            None,
            memory,
            policy,
            None,
        )

    @staticmethod
    def _new(
        var prefix: Self.P,
        var rest: Optional[Self.R],
        var prefix_arrays: Self.PT,
        var rest_arrays: Self.RT,
        var output: Optional[PreparedJsonParserPool],
        memory: PreparedMemory,
        policy: ParsePolicy,
        var validation: Optional[PreparedJsonValidationPool],
    ) raises SchemaIssue -> Self:
        return Self(
            unsafe_selected=prefix^,
            rest=rest^,
            prefix_arrays=prefix_arrays^,
            rest_arrays=rest_arrays^,
            output=output^,
            memory=memory,
            policy=policy,
            validation=validation^,
        )

    def __init__(
        out self,
        *,
        var unsafe_selected: Self.P,
        var rest: Optional[Self.R],
        var prefix_arrays: Self.PT,
        var rest_arrays: Self.RT,
        var output: Optional[PreparedJsonParserPool],
        memory: PreparedMemory,
        policy: ParsePolicy,
        var validation: Optional[PreparedJsonValidationPool],
    ) raises SchemaIssue:
        Self.P.check_roles()
        comptime assert (
            Self.PT.Item == Optional[Self.P.A]
        ), "prefix array must retain optional prefix values"
        comptime assert (
            Self.RT.Item == Self.R.A and Self.R.Encoded == JsonValue
        ), "rest array must retain actual child A"
        comptime if Self.PT.prepared or Self.RT.prepared:
            if not validation:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if (
            unsafe_selected.count() < 0
            or unsafe_selected.count() > policy.limits.collection
            or Bool(rest) != Self.has_rest
        ):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self.required_operands = None
        comptime if Self.PT.prepared or Self.RT.prepared:
            try:
                var operands = PreparedValues[IssueSegment](
                    memory, unsafe_selected.count()
                )
                for index in range(unsafe_selected.count()):
                    var text = EncodingBytes(memory)
                    text.write(index)
                    text.check_write()
                    operands.append(
                        IssueSegment.owned_field(text.as_slice(), memory)
                    )
                self.required_operands = (
                    memory.reserve[PreparedValues[IssueSegment]]()
                    .initialize(operands^)
                    .share()
                )
            except error:
                raise SchemaIssue.backing(error)
        self._ast = SchemaAst.new(SchemaShape.opaque(), memory)
        try:
            self.memory = memory.try_clone()
            self.output = output^
        except error:
            raise SchemaIssue.backing(error)
        self.prefix = unsafe_selected^
        self.rest = rest^
        self.prefix_arrays = prefix_arrays^
        self.rest_arrays = rest_arrays^
        self.policy = policy
        self.validation = validation^

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def try_clone(self) raises MemoryError -> Self:
        var rest: Optional[Self.R] = None
        if self.rest:
            rest = self.rest.value().try_clone()
        var validation: Optional[PreparedJsonValidationPool] = None
        if self.validation:
            validation = self.validation.value().try_clone()
        var operands: Optional[SharedSlot[PreparedValues[IssueSegment]]] = None
        if self.required_operands:
            operands = self.required_operands.value().try_clone()
        var output: Optional[PreparedJsonParserPool] = None
        if self.output:
            output = self.output.value().try_clone()
        return Self(
            unsafe_prefix=self.prefix.try_clone(),
            rest=rest^,
            prefix_arrays=self.prefix_arrays.try_clone(),
            rest_arrays=self.rest_arrays.try_clone(),
            output=output^,
            memory=self.memory.try_clone(),
            policy=self.policy,
            validation=validation^,
            required_operands=operands^,
            ast=self._ast.try_clone(),
        )

    def __init__(
        out self,
        *,
        var unsafe_prefix: Self.P,
        var rest: Optional[Self.R],
        var prefix_arrays: Self.PT,
        var rest_arrays: Self.RT,
        var output: Optional[PreparedJsonParserPool],
        var memory: PreparedMemory,
        policy: ParsePolicy,
        var validation: Optional[PreparedJsonValidationPool],
        var required_operands: Optional[
            SharedSlot[PreparedValues[IssueSegment]]
        ],
        var ast: SchemaAst,
    ):
        self.prefix = unsafe_prefix^
        self.rest = rest^
        self.prefix_arrays = prefix_arrays^
        self.rest_arrays = rest_arrays^
        self.output = output^
        self.memory = memory^
        self.policy = policy
        Self.P.check_roles()
        self.validation = validation^
        self.required_operands = required_operands^
        self._ast = ast^

    def _required(self, index: Int) -> SchemaIssue:
        if not self.required_operands:
            return required_issue(index, self.memory)
        var operands = self.required_operands.value().value().as_span()
        if index < 0 or index >= len(operands):
            return SchemaIssue(SchemaIssueKind.invalid_definition)
        var issue = SchemaIssue(SchemaIssueKind.constraint)
        issue.detail = IssueSegment.field("requiredPrefix")
        try:
            issue.operand = operands[index].try_clone()
        except error:
            return SchemaIssue.backing(error)
        return issue^

    def has_type_validator(self) -> Bool:
        return self.prefix.has_validator() and (
            not Self.has_rest or self.rest.value().has_type_validator()
        )

    def has_writer(self) -> Bool:
        return self.prefix.has_writer() and (
            not Self.has_rest or self.rest.value().has_writer()
        )

    def decode(
        self, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self._decode(input, retain_context(context))

    def decode_unconfigured(
        self, input: JsonValue
    ) raises SchemaIssue -> Self.A:
        return self._decode(input, None)

    def decode_callback_ref(
        self, input: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        return self._decode(
            input, retain_context(context.value()) if context else None
        )

    def _decode(
        self, input: JsonValue, var context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        var policy = self.policy
        if context:
            policy = context.value().policy
        comptime if Self.PT.prepared or Self.RT.prepared:
            self.validation.value().check_parse_limits(input, policy)
        else:
            check_json_limits(input, policy)
        var kind = input.kind()
        if kind != ValueKind.array:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.array, kind
            )
        var count = input.count()
        if count > policy.limits.collection:
            raise SchemaIssue.limit(SchemaResource.Width)
        var values: Self.PT.A
        var remaining: Self.RT.A
        try:
            values = self.prefix_arrays.reserve(
                self.prefix.count(), self.memory
            )
            remaining = self.rest_arrays.reserve(
                max(0, count - self.prefix.count()) if Self.has_rest else 0,
                self.memory,
            )
        except error:
            raise SchemaIssue.backing(error)
        var cursor = input.view().first_child()
        for index in range(self.prefix.count()):
            var value: Optional[Self.P.A] = None
            if index < count:
                var selected = child_at(context, index)
                try:
                    if not cursor:
                        raise SchemaIssue(
                            SchemaIssueKind.collection_limit, 0, count, index
                        )
                    var item = cursor.value()
                    cursor = item.next_sibling()
                    var child = input._materialize(item)
                    value = self.prefix.decode_optional(index, child, selected)
                except issue:
                    raise at_index(issue^, index, self.memory, context)
            elif self.prefix.required(index):
                raise at_index(
                    self._required(index), index, self.memory, context
                )
            try:
                self.prefix_arrays.append(
                    values, rebind_var[Self.PT.Item](value^)
                )
            except error:
                raise SchemaIssue.backing(error)
        for index in range(self.prefix.count(), count):
            comptime if not Self.has_rest:
                raise additional_issue()
            else:
                var selected = child_at(context, index)
                try:
                    if not cursor:
                        raise SchemaIssue(
                            SchemaIssueKind.collection_limit, 0, count, index
                        )
                    var item = cursor.value()
                    cursor = item.next_sibling()
                    var child = input._materialize(item)
                    var decoded = self.rest.value().decode_in_ref(
                        rebind_var[Self.R.Encoded](child^), selected
                    )
                    try:
                        self.rest_arrays.append(
                            remaining, rebind_var[Self.RT.Item](decoded^)
                        )
                    except error:
                        raise SchemaIssue.backing(error)
                except issue:
                    raise at_index(issue^, index, self.memory, context)
        return Self.A(values^, remaining^)

    def _layout(
        self,
        value: Self.A,
        policy: ParsePolicy,
        diagnostic: Bool = True,
        context: Optional[ParseContext] = None,
    ) raises SchemaIssue -> Int:
        def locate(
            var issue: SchemaIssue, index: Int
        ) {self, context} -> SchemaIssue:
            return at_index(issue^, index, self.memory, context)

        return self._layout_with(value, policy, locate, diagnostic)

    def _layout_with[
        L: def(var SchemaIssue, Int) -> SchemaIssue
    ](
        self,
        value: Self.A,
        policy: ParsePolicy,
        locate: L,
        diagnostic: Bool = True,
    ) raises SchemaIssue -> Int:
        var values = self.prefix_arrays.items(value.prefix)
        var rest = self.rest_arrays.items(value.rest)
        if len(values) != self.prefix.count():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var absent = False
        var count = len(rest)
        for index in range(len(values)):
            ref item = rebind[Optional[Self.P.A]](values[index])
            if item and not absent:
                count = Int.max if count == Int.max else count + 1
            elif not item and not self.prefix.required(index):
                absent = True
            else:
                if diagnostic:
                    raise locate(self._required(index), index)
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if len(rest) and (absent or not Self.has_rest):
            if diagnostic:
                raise additional_issue()
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if count > policy.limits.collection:
            raise SchemaIssue.limit(SchemaResource.Width)
        return count

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self._encode(value, retain_context(context))

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        return self._encode(value, None)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        return self._encode(
            value, retain_context(context.value()) if context else None
        )

    def _encode(
        self, value: Self.A, var context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        var policy = self.policy
        if context:
            policy = context.value().policy
        var prefix = self.prefix_arrays.items(value.prefix)
        var rest = self.rest_arrays.items(value.rest)
        if len(prefix) != self.prefix.count():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var document: PreparedJsonDocument
        comptime if Self.PT.prepared or Self.RT.prepared:
            document = admit_document(self.output.value(), policy)
        else:
            document = growing_document(self.memory)
        var root = document.make(
            ValueKind.array, 1, StaticString("").as_bytes()
        )
        var absent = False
        for index in range(len(prefix)):
            ref item = rebind[Optional[Self.P.A]](prefix[index])
            if item and not absent:
                comptime if Self.PT.prepared or Self.RT.prepared:
                    document.preflight_array(root, 1)
                var selected = child_at(context, index)
                var encoded: JsonValue
                try:
                    encoded = self.prefix.encode_optional(
                        index, item.value(), selected
                    )
                except issue:
                    raise at_index(issue^, index, self.memory, context)
                var child = document.copy_value(encoded, 2)
                document.append(root, child, StaticString("").as_bytes())
            elif not item and not self.prefix.required(index):
                absent = True
            else:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if len(rest) and (absent or not Self.has_rest):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        comptime if Self.has_rest:
            for offset in range(len(rest)):
                var index = len(prefix) + offset
                comptime if Self.PT.prepared or Self.RT.prepared:
                    document.preflight_array(root, 1)
                var selected = child_at(context, index)
                var encoded = self.rest.value().encode_in_ref(
                    rebind[Self.R.A](rest[offset]), selected
                )
                var child = document.copy_value(
                    rebind_var[JsonValue](encoded^), 2
                )
                document.append(root, child, StaticString("").as_bytes())
        var result = document^.finish(root)
        comptime if not Self.PT.prepared and not Self.RT.prepared:
            check_json_limits(result, policy)
        return result^

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue where Self.P.supports_validation and (
        not Self.has_rest or conforms_to(Self.R, ValidatingCodec)
    ):
        context.visit()
        self._validate(value, retain_context(context))

    def validate_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue where Self.P.supports_validation and (
        not Self.has_rest or conforms_to(Self.R, ValidatingCodec)
    ):
        self._validate(value, None)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self._validate(
            value, retain_context(context.value()) if context else None
        )

    def _validate(
        self, value: Self.A, var context: Optional[ParseContext]
    ) raises SchemaIssue:
        if not self.has_type_validator():
            raise SchemaIssue(SchemaIssueKind.missing_validator)
        var policy = self.policy
        if context:
            policy = context.value().policy
        _ = self._layout(value, policy, True, context)
        var prefix = self.prefix_arrays.items(value.prefix)
        var rest = self.rest_arrays.items(value.rest)
        for index in range(len(prefix)):
            ref item = rebind[Optional[Self.P.A]](prefix[index])
            if item:
                var selected = child_at(context, index)
                try:
                    self.prefix.validate_optional(index, item.value(), selected)
                except issue:
                    raise at_index(issue^, index, self.memory, context)
        comptime if Self.has_rest and conforms_to(Self.R, ValidatingCodec):
            for offset in range(len(rest)):
                var index = len(prefix) + offset
                var selected = child_at(context, index)
                try:
                    self.rest.value().validate_in_ref(
                        rebind[Self.R.A](rest[offset]), selected
                    )
                except issue:
                    raise at_index(issue^, index, self.memory, context)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue where Self.P.supports_writing and (
        not Self.has_rest or conforms_to(Self.R, WritingCodec)
    ):
        _ = self._layout(value, context.policy)
        var prefix = self.prefix_arrays.items(value.prefix)
        var rest = self.rest_arrays.items(value.rest)
        var start = len(output)
        var emitted = 0
        try:
            emit(output, UInt8(91))
            for index in range(len(prefix)):
                ref item = rebind[Optional[Self.P.A]](prefix[index])
                if item:
                    if emitted:
                        emit(output, UInt8(44))
                    try:
                        var selected = context.child(IssueSegment.index(index))
                        self.prefix.write_at(
                            index, item.value(), output, selected
                        )
                    except issue:
                        raise at_index(issue^, index, self.memory, context)
                    emitted += 1
            comptime if Self.has_rest and conforms_to(Self.R, WritingCodec):
                for offset in range(len(rest)):
                    if emitted:
                        emit(output, UInt8(44))
                    var index = len(prefix) + offset
                    try:
                        var selected = context.child(IssueSegment.index(index))
                        self.rest.value().write(
                            rebind[Self.R.A](rest[offset]), output, selected
                        )
                    except issue:
                        raise at_index(issue^, index, self.memory, context)
                    emitted += 1
            emit(output, UInt8(93))
        except issue:
            try:
                output.truncate(start)
            except:
                pass
            output.clear_write_error()
            raise issue^

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue where Self.P.supports_json_writing and (
        not Self.has_rest or conforms_to(Self.R, JsonWritingCodec)
    ):
        if not self.has_writer():
            raise SchemaIssue(SchemaIssueKind.missing_writer)

        def locate(var issue: SchemaIssue, index: Int) {writer} -> SchemaIssue:
            return writer.issue_at(issue^, IssueSegment.index(index))

        _ = self._layout_with(value, self.policy, locate)
        var prefix = self.prefix_arrays.items(value.prefix)
        var rest = self.rest_arrays.items(value.rest)
        writer.begin_array()
        for index in range(len(prefix)):
            ref item = rebind[Optional[Self.P.A]](prefix[index])
            if item:
                try:
                    self.prefix.write_json_at(index, item.value(), writer)
                except issue:
                    raise writer.issue_at(issue^, IssueSegment.index(index))
        comptime if Self.has_rest and conforms_to(Self.R, JsonWritingCodec):
            for offset in range(len(rest)):
                try:
                    self.rest.value().write_json_ref(
                        rebind[Self.R.A](rest[offset]), writer
                    )
                except issue:
                    raise writer.issue_at(
                        issue^, IssueSegment.index(len(prefix) + offset)
                    )
        writer.end_array()


from .array import OrdinaryArrayTarget, ManagedArrayTarget
from ..prepared_array import PreparedJsonArrayPool


@fieldwise_init
struct NoRest[T: Movable & Deinitable](ReusablePureCodec):
    comptime A = Self.T
    comptime Encoded = JsonValue

    def try_clone(self) raises MemoryError -> Self:
        return Self()

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)


def json_prefix_rest[
    P: PrefixCodecs, R: ReusablePureCodec
](
    var prefix: P,
    var rest: R,
    output: PreparedJsonParserPool,
    memory: PreparedMemory,
    policy: ParsePolicy,
) raises SchemaIssue -> JsonPrefixCodec[
    P, R, OrdinaryArrayTarget[Optional[P.A]], OrdinaryArrayTarget[R.A], True
]:
    return JsonPrefixCodec[
        P, R, OrdinaryArrayTarget[Optional[P.A]], OrdinaryArrayTarget[R.A], True
    ](
        prefix^,
        rest^,
        OrdinaryArrayTarget[Optional[P.A]](),
        OrdinaryArrayTarget[R.A](),
        output,
        memory,
        policy,
    )


def json_prefix_rest[
    P: PrefixCodecs, B: Movable & Deinitable
](
    var prefix: P,
    rest: NoneType,
    output: PreparedJsonParserPool,
    memory: PreparedMemory,
    policy: ParsePolicy,
) raises SchemaIssue -> JsonPrefixCodec[
    P,
    NoRest[B],
    OrdinaryArrayTarget[Optional[P.A]],
    OrdinaryArrayTarget[B],
    False,
]:
    return JsonPrefixCodec[
        P,
        NoRest[B],
        OrdinaryArrayTarget[Optional[P.A]],
        OrdinaryArrayTarget[B],
        False,
    ](
        prefix^,
        None,
        OrdinaryArrayTarget[Optional[P.A]](),
        OrdinaryArrayTarget[B](),
        output,
        memory,
        policy,
    )


def json_prepared_prefix_rest[
    P: PrefixCodecs, R: ReusablePureCodec
](
    var prefix: P,
    var rest: R,
    var prefix_arrays: PreparedJsonArrayPool[Optional[P.A]],
    var rest_arrays: PreparedJsonArrayPool[R.A],
    output: PreparedJsonParserPool,
    memory: PreparedMemory,
    policy: ParsePolicy,
    var validation: PreparedJsonValidationPool,
) raises SchemaIssue -> JsonPrefixCodec[
    P, R, ManagedArrayTarget[Optional[P.A]], ManagedArrayTarget[R.A], True
]:
    return JsonPrefixCodec[
        P, R, ManagedArrayTarget[Optional[P.A]], ManagedArrayTarget[R.A], True
    ](
        prefix^,
        rest^,
        ManagedArrayTarget[Optional[P.A]](prefix_arrays^),
        ManagedArrayTarget[R.A](rest_arrays^),
        output,
        memory,
        policy,
        validation^,
    )


def json_prepared_prefix_rest[
    P: PrefixCodecs, B: Movable & Deinitable
](
    var prefix: P,
    rest: NoneType,
    var prefix_arrays: PreparedJsonArrayPool[Optional[P.A]],
    var rest_arrays: PreparedJsonArrayPool[B],
    output: PreparedJsonParserPool,
    memory: PreparedMemory,
    policy: ParsePolicy,
    var validation: PreparedJsonValidationPool,
) raises SchemaIssue -> JsonPrefixCodec[
    P,
    NoRest[B],
    ManagedArrayTarget[Optional[P.A]],
    ManagedArrayTarget[B],
    False,
]:
    return JsonPrefixCodec[
        P,
        NoRest[B],
        ManagedArrayTarget[Optional[P.A]],
        ManagedArrayTarget[B],
        False,
    ](
        prefix^,
        None,
        ManagedArrayTarget[Optional[P.A]](prefix_arrays^),
        ManagedArrayTarget[B](rest_arrays^),
        output,
        memory,
        policy,
        validation^,
    )


from ..prepared_array import PreparedJsonArray

comptime PrefixValue[
    A: Movable & Deinitable, B: Movable & Deinitable
] = _PrefixValue[PreparedValues[Optional[A]], PreparedValues[B]]
comptime PreparedPrefixValue[
    A: Movable & Deinitable, B: Movable & Deinitable
] = _PrefixValue[PreparedJsonArray[Optional[A]], PreparedJsonArray[B]]


@fieldwise_init
struct PrefixElement[C: ReusablePureCodec](Movable):
    var codec: Self.C
    var required: Bool


comptime PreparedPrefixElement[C: ReusablePureCodec] = PrefixElement[C]


@fieldwise_init
struct _PrefixElements[C: ReusablePureCodec](Movable):
    var elements: PreparedValues[PrefixElement[Self.C]]
    var validator: Bool
    var writer: Bool


@fieldwise_init
struct PrefixVector[C: ReusablePureCodec](PrefixCodecs):
    comptime A = Self.C.A
    comptime supports_validation = conforms_to(Self.C, ValidatingCodec)
    comptime supports_writing = conforms_to(Self.C, WritingCodec)
    comptime supports_json_writing = conforms_to(Self.C, JsonWritingCodec)
    var owner: SharedSlot[_PrefixElements[Self.C]]

    @staticmethod
    def check_roles():
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "prefix child encoding must be JsonValue"

    @staticmethod
    def prepare(
        var elements: PreparedValues[PrefixElement[Self.C]],
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        Self.check_roles()
        var validator = True
        var writer = True
        var values = elements.as_span()
        for index in range(len(values)):
            validator = validator and values[index].codec.has_type_validator()
            writer = writer and values[index].codec.has_writer()
        return Self(
            memory.reserve[_PrefixElements[Self.C]]()
            .initialize(_PrefixElements[Self.C](elements^, validator, writer))
            .share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone())

    def count(self) -> Int:
        return len(self.owner.value().elements)

    def has_validator(self) -> Bool:
        return self.owner.value().validator

    def has_writer(self) -> Bool:
        return self.owner.value().writer

    def required(self, index: Int) -> Bool:
        var values = self.owner.value().elements.as_span()
        return index >= 0 and index < len(values) and values[index].required

    def decode_at(
        self, index: Int, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        var selected = retain_context(context)
        return self.decode_optional(index, input, selected)

    def decode_optional(
        self, index: Int, input: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        var values = self.owner.value().elements.as_span()
        if index < 0 or index >= len(values):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var encoded: Self.C.Encoded
        try:
            encoded = rebind_var[Self.C.Encoded](input.try_clone())
        except error:
            raise SchemaIssue.backing(error)
        return values[index].codec.decode_in_ref(encoded, context)

    def encode_at(
        self, index: Int, input: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        var selected = retain_context(context)
        return self.encode_optional(index, input, selected)

    def encode_optional(
        self, index: Int, input: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        var values = self.owner.value().elements.as_span()
        if index < 0 or index >= len(values):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return rebind_var[JsonValue](
            values[index].codec.encode_in_ref(input, context)
        )

    def validate_at(
        self, index: Int, input: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        var selected = retain_context(context)
        self.validate_optional(index, input, selected)

    def validate_optional(
        self, index: Int, input: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        var values = self.owner.value().elements.as_span()
        if index < 0 or index >= len(values):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        values[index].codec.validate_in_ref(input, context)

    def write_at(
        self,
        index: Int,
        input: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue:
        var values = self.owner.value().elements.as_span()
        if index < 0 or index >= len(values):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        comptime if conforms_to(Self.C, WritingCodec):
            values[index].codec.write(input, output, context)
        else:
            raise SchemaIssue(SchemaIssueKind.missing_writer)

    def write_json_at(
        self, index: Int, input: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        var values = self.owner.value().elements.as_span()
        if index < 0 or index >= len(values):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        values[index].codec.write_json_ref(input, writer)


def json_prefix_rest[
    C: ReusablePureCodec, R: ReusablePureCodec
](
    var prefix: PreparedValues[PrefixElement[C]],
    var rest: R,
    output: PreparedJsonParserPool,
    memory: PreparedMemory,
    policy: ParsePolicy,
) raises SchemaIssue -> JsonPrefixCodec[
    PrefixVector[C],
    R,
    OrdinaryArrayTarget[Optional[C.A]],
    OrdinaryArrayTarget[R.A],
    True,
]:
    var selected: PrefixVector[C]
    try:
        selected = PrefixVector[C].prepare(prefix^, memory)
    except error:
        raise SchemaIssue.backing(error)
    return json_prefix_rest(selected^, rest^, output, memory, policy)


def json_prepared_prefix_rest[
    C: ReusablePureCodec, R: ReusablePureCodec
](
    var prefix: PreparedValues[PrefixElement[C]],
    var rest: R,
    var prefix_arrays: PreparedJsonArrayPool[Optional[C.A]],
    var rest_arrays: PreparedJsonArrayPool[R.A],
    output: PreparedJsonParserPool,
    memory: PreparedMemory,
    policy: ParsePolicy,
    var validation: PreparedJsonValidationPool,
) raises SchemaIssue -> JsonPrefixCodec[
    PrefixVector[C],
    R,
    ManagedArrayTarget[Optional[C.A]],
    ManagedArrayTarget[R.A],
    True,
]:
    var selected: PrefixVector[C]
    try:
        selected = PrefixVector[C].prepare(prefix^, memory)
    except error:
        raise SchemaIssue.backing(error)
    return json_prepared_prefix_rest(
        selected^,
        rest^,
        prefix_arrays^,
        rest_arrays^,
        output,
        memory,
        policy,
        validation^,
    )


def json_prefix_rest[
    P: PrefixCodecs, R: ReusablePureCodec
](
    var prefix: P, var rest: R, memory: PreparedMemory, policy: ParsePolicy
) raises SchemaIssue -> JsonPrefixCodec[
    P, R, OrdinaryArrayTarget[Optional[P.A]], OrdinaryArrayTarget[R.A], True
]:
    return JsonPrefixCodec[
        P, R, OrdinaryArrayTarget[Optional[P.A]], OrdinaryArrayTarget[R.A], True
    ](
        prefix^,
        rest^,
        OrdinaryArrayTarget[Optional[P.A]](),
        OrdinaryArrayTarget[R.A](),
        memory,
        policy,
    )


def json_prefix_rest[
    P: PrefixCodecs, B: Movable & Deinitable
](
    var prefix: P, rest: NoneType, memory: PreparedMemory, policy: ParsePolicy
) raises SchemaIssue -> JsonPrefixCodec[
    P,
    NoRest[B],
    OrdinaryArrayTarget[Optional[P.A]],
    OrdinaryArrayTarget[B],
    False,
]:
    return JsonPrefixCodec[
        P,
        NoRest[B],
        OrdinaryArrayTarget[Optional[P.A]],
        OrdinaryArrayTarget[B],
        False,
    ](
        prefix^,
        None,
        OrdinaryArrayTarget[Optional[P.A]](),
        OrdinaryArrayTarget[B](),
        memory,
        policy,
    )


def json_prefix_rest[
    C: ReusablePureCodec, R: ReusablePureCodec
](
    var prefix: PreparedValues[PrefixElement[C]],
    var rest: R,
    memory: PreparedMemory,
    policy: ParsePolicy,
) raises SchemaIssue -> JsonPrefixCodec[
    PrefixVector[C],
    R,
    OrdinaryArrayTarget[Optional[C.A]],
    OrdinaryArrayTarget[R.A],
    True,
]:
    var selected: PrefixVector[C]
    try:
        selected = PrefixVector[C].prepare(prefix^, memory)
    except error:
        raise SchemaIssue.backing(error)
    return json_prefix_rest(selected^, rest^, memory, policy)
