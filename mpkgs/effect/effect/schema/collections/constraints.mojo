"""Source-ordered array constraints with genuine equality and owned resources."""
from ..codec import (
    ReusablePureCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec,
    JsonWritingCodec,
)
from ..ast import HasSchemaAst, SchemaAst, SchemaShape
from ..json import JsonValue, PreparedJsonParserPool, ValueKind
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind, SchemaResource, IssueSegment
from ..owned_writer import JsonWriter
from ..prepared_array import PreparedJsonArrayPool
from ..validation import check_json_limits
from ..validation_pool import PreparedJsonValidationPool
from ..numbers.literal import numeric_structural_equal
from ...encoding.bytes import PreparedBytes, PreparedBytePool
from ...encoding.owned import EncodingBytes
from ...memory.storage import PreparedMemory, MemoryError
from .array import (
    ArrayTarget,
    JsonArrayCodec,
    OrdinaryArrayTarget,
    ManagedArrayTarget,
    at_index,
)
from ._context import json_policy, retain_context
from std.builtin.rebind import rebind


struct ArrayConstraints(ImplicitlyCopyable):
    var minimum: Int
    var maximum: Int
    var unique: Bool

    def __init__(out self, minimum: Int, maximum: Int, unique: Bool = False):
        self.minimum = minimum
        self.maximum = maximum
        self.unique = unique


def _bounds(
    constraints: ArrayConstraints, policy: ParsePolicy
) raises SchemaIssue:
    if (
        constraints.minimum < 0
        or constraints.minimum > constraints.maximum
        or constraints.maximum > policy.limits.collection
    ):
        raise SchemaIssue(SchemaIssueKind.invalid_definition)


def unique_issue() -> SchemaIssue:
    var issue = SchemaIssue(SchemaIssueKind.constraint)
    issue.detail = IssueSegment.field("uniqueItems")
    issue.operand = IssueSegment.field("true")
    return issue^


struct JsonArrayConstraintsCodec[
    C: ReusablePureCodec & HasSchemaAst, T: ArrayTarget
](
    HasSchemaAst,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredValidatingCodec,
    WritingCodec where conforms_to(C, WritingCodec),
):
    comptime A = Self.T.A
    comptime Encoded = JsonValue
    var base: JsonArrayCodec[Self.C, Self.T]
    var constraints: ArrayConstraints
    var policy: ParsePolicy
    var length_operand: IssueSegment
    var _ast: SchemaAst
    var _validation: Optional[PreparedJsonValidationPool]

    def __init__(
        out self,
        var base: JsonArrayCodec[Self.C, Self.T],
        constraints: ArrayConstraints,
        policy: ParsePolicy,
    ) raises SchemaIssue:
        comptime assert (
            not Self.T.prepared
        ), "managed array constraints require a validation pool"
        self = Self(base^, constraints, policy, validation=None)

    def __init__(
        out self,
        var base: JsonArrayCodec[Self.C, Self.T],
        constraints: ArrayConstraints,
        policy: ParsePolicy,
        names: PreparedBytePool,
    ) raises SchemaIssue:
        comptime assert (
            not Self.T.prepared
        ), "managed array constraints require a validation pool"
        self = Self(base^, constraints, policy)

    def __init__(
        out self,
        var base: JsonArrayCodec[Self.C, Self.T],
        constraints: ArrayConstraints,
        policy: ParsePolicy,
        *,
        var validation: Optional[PreparedJsonValidationPool],
    ) raises SchemaIssue:
        _bounds(constraints, policy)
        comptime if Self.T.prepared:
            if not validation:
                raise SchemaIssue.backing(
                    MemoryError(MemoryError.MissingRuntimeStorage)
                )
        var source: SchemaAst
        try:
            source = base.ast().try_clone()
            var operand = EncodingBytes(base.memory)
            operand.write(constraints.minimum, "..=", constraints.maximum)
            operand.check_write()
            self.length_operand = IssueSegment.owned_field(
                operand.as_slice(), base.memory
            )
        except error:
            raise SchemaIssue.backing(error)
        var shape = SchemaShape.checked_named(
            source^, "array_constraints", base.memory
        )
        self._ast = SchemaAst.new(shape^, base.memory)
        self.base = base^
        self.constraints = constraints
        self.policy = policy
        self._validation = validation^

    def __init__(
        out self,
        *,
        var base: JsonArrayCodec[Self.C, Self.T],
        constraints: ArrayConstraints,
        policy: ParsePolicy,
        var length_operand: IssueSegment,
        var ast: SchemaAst,
        var validation: Optional[PreparedJsonValidationPool],
    ):
        self.base = base^
        self.constraints = constraints
        self.policy = policy
        self.length_operand = length_operand^
        self._ast = ast^
        self._validation = validation^

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def try_clone(self) raises MemoryError -> Self:
        var validation: Optional[PreparedJsonValidationPool] = None
        if self._validation:
            validation = self._validation.value().try_clone()
        return Self(
            base=self.base.try_clone(),
            constraints=self.constraints,
            policy=self.policy,
            length_operand=self.length_operand.try_clone(),
            ast=self._ast.try_clone(),
            validation=validation^,
        )

    def has_type_validator(self) -> Bool:
        return self.base.has_type_validator() and (
            not self.constraints.unique or self.base.element.has_equivalence()
        )

    def has_writer(self) -> Bool:
        return self.base.has_writer() and (
            not self.constraints.unique or self.base.element.has_equivalence()
        )

    def _length(self, count: Int, policy: ParsePolicy) raises SchemaIssue:
        if count > policy.limits.collection:
            raise SchemaIssue.limit(SchemaResource.Width)
        if count < self.constraints.minimum or count > self.constraints.maximum:
            var issue = SchemaIssue(SchemaIssueKind.constraint)
            issue.detail = IssueSegment.field("arrayLength")
            try:
                issue.operand = self.length_operand.try_clone()
            except error:
                raise SchemaIssue.backing(error)
            raise issue^

    def _encoded_unique(
        self, value: JsonValue, context: Optional[ParseContext]
    ) raises SchemaIssue:
        if not self.constraints.unique:
            return
        var first = value.view().first_child()
        var current = first
        var index = 0
        while current:
            var previous = first
            for _ in range(index):
                if not previous:
                    raise SchemaIssue(SchemaIssueKind.invalid_definition)
                if numeric_structural_equal(previous.value(), current.value()):
                    raise at_index(
                        unique_issue(), index, self.base.memory, context
                    )
                previous = previous.value().next_sibling()
            current = current.value().next_sibling()
            if index == Int.max:
                raise SchemaIssue.backing(
                    MemoryError(MemoryError.ArithmeticOverflow)
                )
            index += 1

    def _typed_unique(
        self, value: Self.A, context: Optional[ParseContext]
    ) raises SchemaIssue:
        if not self.constraints.unique:
            return
        if not self.base.element.has_equivalence():
            raise SchemaIssue(SchemaIssueKind.missing_validator)
        var items = self.base.target.items(value)
        for index in range(len(items)):
            for previous in range(index):
                var equal = self.base.element.try_equivalent(
                    rebind[Self.C.A](items[previous]),
                    rebind[Self.C.A](items[index]),
                )
                if not equal:
                    raise SchemaIssue(SchemaIssueKind.missing_validator)
                if equal.value():
                    raise at_index(
                        unique_issue(), index, self.base.memory, context
                    )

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
        var active = json_policy(context, self.policy)
        comptime if Self.T.prepared:
            if not self._validation:
                raise SchemaIssue.backing(
                    MemoryError(MemoryError.MissingRuntimeStorage)
                )
            self._validation.value().check_parse_limits(value, active)
        else:
            check_json_limits(value, active)
        if value.kind() != ValueKind.array:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self._length(value.count(), active)
        self._encoded_unique(value, context)
        return self.base.decode_in_ref(value, context)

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
        self._length(
            len(self.base.target.items(value)),
            json_policy(context, self.policy),
        )
        var encoded = self.base.encode_in_ref(value, context)
        if self.constraints.unique and encoded.kind() != ValueKind.array:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self._encoded_unique(encoded, context)
        return encoded^

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        var selected = retain_context(context)
        self.validate_callback_ref(value, selected)

    def validate_ref(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        self.validate(value, context)

    def validate_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            context.value().visit()
        self.validate_callback_ref(value, context)

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        var selected: Optional[ParseContext] = None
        self.validate_callback_ref(value, selected)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if not self.has_type_validator():
            raise SchemaIssue(SchemaIssueKind.missing_validator)
        self._length(
            len(self.base.target.items(value)),
            json_policy(context, self.policy),
        )
        self._typed_unique(value, context)
        self.base.validate_in_ref(value, context)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue where conforms_to(Self.C, WritingCodec):
        context.visit()
        if not self.has_writer():
            raise SchemaIssue(SchemaIssueKind.missing_writer)
        self._length(len(self.base.target.items(value)), self.policy)
        self._typed_unique(value, None)
        self.base.write(value, output, context)

    def write_raw_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        self.write_into(value, writer)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        if not self.has_writer():
            raise SchemaIssue(SchemaIssueKind.missing_writer)
        self._length(len(self.base.target.items(value)), self.policy)
        self._typed_unique(value, None)
        self.base.write_json_ref(value, writer)


def json_array_constraints[
    C: ReusablePureCodec & HasSchemaAst
](
    var element: C,
    constraints: ArrayConstraints,
    policy: ParsePolicy,
    memory: PreparedMemory,
) raises SchemaIssue -> JsonArrayConstraintsCodec[C, OrdinaryArrayTarget[C.A]]:
    _bounds(constraints, policy)
    var base = JsonArrayCodec[C](
        element^,
        OrdinaryArrayTarget[C.A](),
        memory,
        policy.limits.collection,
        policy,
    )
    return JsonArrayConstraintsCodec[C, OrdinaryArrayTarget[C.A]](
        base^, constraints, policy
    )


def json_array_constraints[
    C: ReusablePureCodec & HasSchemaAst
](
    var element: C,
    constraints: ArrayConstraints,
    policy: ParsePolicy,
    output: PreparedJsonParserPool,
    memory: PreparedMemory,
    names: PreparedBytePool,
) raises SchemaIssue -> JsonArrayConstraintsCodec[C, OrdinaryArrayTarget[C.A]]:
    return json_array_constraints(element^, constraints, policy, memory)


def json_prepared_array_constraints[
    C: ReusablePureCodec & HasSchemaAst
](
    var element: C,
    constraints: ArrayConstraints,
    policy: ParsePolicy,
    var arrays: PreparedJsonArrayPool[C.A],
    output: PreparedJsonParserPool,
    validation: PreparedJsonValidationPool,
    memory: PreparedMemory,
) raises SchemaIssue -> JsonArrayConstraintsCodec[C, ManagedArrayTarget[C.A]]:
    _bounds(constraints, policy)
    var base = JsonArrayCodec[C, ManagedArrayTarget[C.A]](
        element^,
        ManagedArrayTarget[C.A](arrays^),
        output,
        memory,
        policy.limits.collection,
        policy,
    )
    var retained: Optional[PreparedJsonValidationPool]
    try:
        retained = validation.try_clone()
    except error:
        raise SchemaIssue.backing(error)
    return JsonArrayConstraintsCodec[C, ManagedArrayTarget[C.A]](
        base^, constraints, policy, validation=retained^
    )
