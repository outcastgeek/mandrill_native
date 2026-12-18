"""Ordered any/one/all probes with owned results and one invocation budget."""
from std.utils import Variant
from std.builtin.rebind import rebind_var
from ..codec import (
    RawPureCodec,
    ReusablePureCodec,
    ValidatingCodec,
    JsonWritingCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec,
)
from ..ast import HasSchemaAst, SchemaAst, SchemaShape, SchemaProperty
from ..ast_text import SchemaText
from ..json import JsonValue, PreparedJsonParserPool
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ..issue_memory import (
    PreparedIssueMemory,
    PreparedMatchIndices,
    selected_issue_at,
)
from ..validation_pool import PreparedJsonValidationPool, physical_cause
from ..validation import check_prepared_json
from ..validation import check_json_limits
from .budget import Budget
from ..prepared_array import (
    PreparedJsonArrayPool,
    PreparedJsonArray,
    PreparedJsonArrayBuilder,
)
from ..document import admit_document, growing_document
from ..writer import PreparedJsonWriterPool
from ..owned_writer import JsonWriter
from ...memory.buffer import PreparedValues
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError
from ...encoding.bytes import PreparedBytePool, SharedPreparedBytes


@fieldwise_init
struct AlternativeMatch[A: Movable & Deinitable](Movable):
    var index: Int
    var value: Self.A

    def into_value(deinit self) -> Self.A:
        return self.value^


struct MatchValues[A: Movable & Deinitable](Movable, Sized):
    var _arm: Variant[
        PreparedValues[AlternativeMatch[Self.A]],
        PreparedJsonArray[AlternativeMatch[Self.A]],
    ]

    def __init__(
        out self,
        *,
        var arm: Variant[
            PreparedValues[AlternativeMatch[Self.A]],
            PreparedJsonArray[AlternativeMatch[Self.A]],
        ],
    ):
        self._arm = arm^

    @staticmethod
    def ordinary(memory: PreparedMemory, count: Int) raises MemoryError -> Self:
        return Self(
            arm=Variant[
                PreparedValues[AlternativeMatch[Self.A]],
                PreparedJsonArray[AlternativeMatch[Self.A]],
            ](PreparedValues[AlternativeMatch[Self.A]](memory, count))
        )

    @staticmethod
    def prepared(
        pool: PreparedJsonArrayPool[AlternativeMatch[Self.A]], count: Int
    ) raises MemoryError -> Self:
        var rows = pool.reserve()
        if rows.capacity() < count:
            raise MemoryError(MemoryError.NoSlot, count, rows.capacity())
        return Self(
            arm=Variant[
                PreparedValues[AlternativeMatch[Self.A]],
                PreparedJsonArray[AlternativeMatch[Self.A]],
            ](rows^)
        )

    def __len__(self) -> Int:
        if self._arm.isa[PreparedValues[AlternativeMatch[Self.A]]]():
            return len(self._arm[PreparedValues[AlternativeMatch[Self.A]]])
        return len(self._arm[PreparedJsonArray[AlternativeMatch[Self.A]]])

    def as_slice(
        self,
    ) -> Span[mut=False, AlternativeMatch[Self.A], origin_of(self)]:
        var data = (
            self._arm[PreparedValues[AlternativeMatch[Self.A]]]
            .as_span() if self._arm.isa[
                PreparedValues[AlternativeMatch[Self.A]]
            ]() else self._arm[PreparedJsonArray[AlternativeMatch[Self.A]]]
            .as_slice()
        )
        return Span(
            unsafe_ptr=Pointer[AlternativeMatch[Self.A], origin_of(self)](
                unsafe_from_address=Int(data.unsafe_ptr())
            ),
            length=len(data),
        )

    def append(mut self, index: Int, var value: Self.A) raises MemoryError:
        comptime Item = AlternativeMatch[Self.A]
        if self._arm.isa[PreparedValues[Item]]():
            self._arm[PreparedValues[Item]].append(Item(index, value^))
        else:
            self._arm[PreparedJsonArray[Item]].append(Item(index, value^))

    def remove_first(mut self) -> Optional[AlternativeMatch[Self.A]]:
        if self._arm.isa[PreparedValues[AlternativeMatch[Self.A]]]():
            return self._arm[
                PreparedValues[AlternativeMatch[Self.A]]
            ].pop_front()
        return self._arm[
            PreparedJsonArray[AlternativeMatch[Self.A]]
        ].remove_first()


@fieldwise_init
struct AnyOfValue[A: Movable & Deinitable](Movable):
    var _input: JsonValue
    var _matches: MatchValues[Self.A]

    def input(ref self) -> ref[self] JsonValue:
        return self._input

    def matches(
        self,
    ) -> Span[mut=False, AlternativeMatch[Self.A], origin_of(self)]:
        var data = self._matches.as_slice()
        return Span(
            unsafe_ptr=Pointer[AlternativeMatch[Self.A], origin_of(self)](
                unsafe_from_address=Int(data.unsafe_ptr())
            ),
            length=len(data),
        )


comptime PreparedAnyOfValue[A: Movable & Deinitable] = AnyOfValue[A]


struct MatchIndices(Movable, Sized):
    var _arm: Variant[PreparedValues[Int], PreparedMatchIndices]

    def __init__(
        out self, *, var arm: Variant[PreparedValues[Int], PreparedMatchIndices]
    ):
        self._arm = arm^

    def __len__(self) -> Int:
        return len(self.as_slice())

    def as_slice(self) -> Span[mut=False, Int, origin_of(self)]:
        var data = (
            self._arm[PreparedValues[Int]]
            .as_span() if self._arm.isa[PreparedValues[Int]]() else self._arm[
                PreparedMatchIndices
            ]
            .as_slice()
        )
        return Span(
            unsafe_ptr=Pointer[Int, origin_of(self)](
                unsafe_from_address=Int(data.unsafe_ptr())
            ),
            length=len(data),
        )

    def append(mut self, index: Int) raises MemoryError:
        if self._arm.isa[PreparedValues[Int]]():
            self._arm[PreparedValues[Int]].append(index)
        else:
            self._arm[PreparedMatchIndices].push(index)

    def into_issue(deinit self) -> SchemaIssue:
        if self._arm.isa[PreparedMatchIndices]():
            var values = self._arm^.unwrap[PreparedMatchIndices]()
            return values^.into_issue()
        var values = self._arm^.unwrap[PreparedValues[Int]]()
        var issue = SchemaIssue(SchemaIssueKind.ambiguous_alternatives)
        issue._ordinary_matches = values^
        return issue^


trait AlternativeCases(Deinitable, Movable):
    comptime Value: Movable & Deinitable
    comptime supports_validation: Bool
    comptime supports_writing: Bool
    comptime supports_unconfigured: Bool
    comptime supports_unconfigured_validation: Bool

    def has_validator(self) -> Bool:
        ...

    def has_writer(self) -> Bool:
        ...

    def count(self) -> Int:
        ...

    def try_clone(self) raises MemoryError -> Self:
        ...

    def decode(
        self, index: Int, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.Value:
        ...

    def encode(
        self, index: Int, value: Self.Value, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        ...

    def decode_unconfigured(
        self, index: Int, input: JsonValue
    ) raises SchemaIssue -> Self.Value:
        ...

    def encode_unconfigured(
        self, index: Int, value: Self.Value
    ) raises SchemaIssue -> JsonValue:
        ...

    def validate(
        self, index: Int, value: Self.Value, mut context: ParseContext
    ) raises SchemaIssue:
        ...

    def validate_unconfigured(
        self, index: Int, value: Self.Value
    ) raises SchemaIssue:
        ...

    def write(
        self, index: Int, value: Self.Value, mut writer: JsonWriter
    ) raises SchemaIssue:
        ...

    def ast_children(
        self, mut children: PreparedValues[SchemaProperty]
    ) raises SchemaIssue:
        ...


@fieldwise_init
struct NoAlternatives[A: Movable & Deinitable](AlternativeCases):
    comptime Value = Self.A
    comptime supports_validation = True
    comptime supports_writing = True
    comptime supports_unconfigured = True
    comptime supports_unconfigured_validation = True

    def has_validator(self) -> Bool:
        return True

    def has_writer(self) -> Bool:
        return True

    def count(self) -> Int:
        return 0

    def try_clone(self) raises MemoryError -> Self:
        return Self()

    def decode(
        self, index: Int, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def encode(
        self, index: Int, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def decode_unconfigured(
        self, index: Int, input: JsonValue
    ) raises SchemaIssue -> Self.A:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def encode_unconfigured(
        self, index: Int, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def validate(
        self, index: Int, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def validate_unconfigured(
        self, index: Int, value: Self.A
    ) raises SchemaIssue:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def write(
        self, index: Int, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def ast_children(
        self, mut children: PreparedValues[SchemaProperty]
    ) raises SchemaIssue:
        pass


@fieldwise_init
struct AlternativeCase[
    Tail: AlternativeCases, C: ReusablePureCodec & HasSchemaAst
](AlternativeCases):
    comptime Value = Self.Tail.Value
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
    var codec: Self.C

    def has_validator(self) -> Bool:
        return self.tail.has_validator() and self.codec.has_type_validator()

    def has_writer(self) -> Bool:
        return self.tail.has_writer() and self.codec.has_writer()

    def count(self) -> Int:
        return self.tail.count() + 1

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.tail.try_clone(), self.codec.try_clone())

    def decode(
        self, index: Int, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.Value:
        comptime assert (
            Self.C.A == Self.Value and Self.C.Encoded == JsonValue
        ), "alternatives must share exact application and JSON roles"
        if index < self.tail.count():
            return self.tail.decode(index, input, context)
        if index != self.tail.count():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var result = self.codec.decode(
            Pointer(to=input).unsafe_bitcast[Self.C.Encoded]()[], context
        )
        return rebind_var[Self.Value](result^)

    def encode(
        self, index: Int, value: Self.Value, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        comptime assert (
            Self.C.A == Self.Value and Self.C.Encoded == JsonValue
        ), "alternatives must share exact application and JSON roles"
        if index < self.tail.count():
            return self.tail.encode(index, value, context)
        if index != self.tail.count():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var result = self.codec.encode(
            Pointer(to=value).unsafe_bitcast[Self.C.A]()[], context
        )
        return rebind_var[JsonValue](result^)

    def validate(
        self, index: Int, value: Self.Value, mut context: ParseContext
    ) raises SchemaIssue:
        comptime assert (
            Self.C.A == Self.Value
        ), "alternative validator must borrow exact A"
        if index < self.tail.count():
            self.tail.validate(index, value, context)
            return
        if index != self.tail.count():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self.codec.validate_ref(
            Pointer(to=value).unsafe_bitcast[Self.C.A]()[], context
        )

    def write(
        self, index: Int, value: Self.Value, mut writer: JsonWriter
    ) raises SchemaIssue:
        comptime assert (
            Self.C.A == Self.Value
        ), "alternative writer must borrow exact A"
        if index < self.tail.count():
            self.tail.write(index, value, writer)
            return
        if index != self.tail.count():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self.codec.write_json_ref(
            Pointer(to=value).unsafe_bitcast[Self.C.A]()[], writer
        )

    def decode_unconfigured(
        self, index: Int, input: JsonValue
    ) raises SchemaIssue -> Self.Value:
        comptime assert (
            Self.C.A == Self.Value and Self.C.Encoded == JsonValue
        ), "alternative roles must agree"
        if index < self.tail.count():
            return self.tail.decode_unconfigured(index, input)
        if index != self.tail.count():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var context: Optional[ParseContext] = None
        var result = self.codec.decode_in_ref(
            Pointer(to=input).unsafe_bitcast[Self.C.Encoded]()[], context
        )
        return rebind_var[Self.Value](result^)

    def encode_unconfigured(
        self, index: Int, value: Self.Value
    ) raises SchemaIssue -> JsonValue:
        comptime assert (
            Self.C.A == Self.Value and Self.C.Encoded == JsonValue
        ), "alternative roles must agree"
        if index < self.tail.count():
            return self.tail.encode_unconfigured(index, value)
        if index != self.tail.count():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var context: Optional[ParseContext] = None
        var result = self.codec.encode_in_ref(
            Pointer(to=value).unsafe_bitcast[Self.C.A]()[], context
        )
        return rebind_var[JsonValue](result^)

    def validate_unconfigured(
        self, index: Int, value: Self.Value
    ) raises SchemaIssue:
        comptime assert (
            Self.C.A == Self.Value
        ), "alternative validator must borrow exact A"
        if index < self.tail.count():
            self.tail.validate_unconfigured(index, value)
            return
        if index != self.tail.count():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var context: Optional[ParseContext] = None
        self.codec.validate_in_ref(
            Pointer(to=value).unsafe_bitcast[Self.C.A]()[], context
        )

    def ast_children(
        self, mut children: PreparedValues[SchemaProperty]
    ) raises SchemaIssue:
        self.tail.ast_children(children)
        try:
            children.append(SchemaProperty.child(self.codec.ast().try_clone()))
        except error:
            raise SchemaIssue.backing(error)


def alternatives[A: Movable & Deinitable]() -> NoAlternatives[A]:
    return NoAlternatives[A]()


def alternative[
    Tail: AlternativeCases, C: ReusablePureCodec & HasSchemaAst
](var previous: Tail, var codec: C) -> AlternativeCase[Tail, C]:
    comptime assert (
        C.A == Tail.Value and C.Encoded == JsonValue
    ), "alternative child must preserve A and JSON roles"
    return AlternativeCase(previous^, codec^)


struct _Errors(Movable):
    var _arm: Variant[
        PreparedValues[SchemaIssue], PreparedJsonArrayBuilder[SchemaIssue]
    ]

    def __init__(
        out self,
        *,
        var arm: Variant[
            PreparedValues[SchemaIssue], PreparedJsonArrayBuilder[SchemaIssue]
        ],
    ):
        self._arm = arm^

    @staticmethod
    def reserve(
        memory: PreparedMemory,
        count: Int,
        prepared: Optional[PreparedIssueMemory],
    ) raises MemoryError -> Self:
        if prepared:
            return Self(
                arm=Variant[
                    PreparedValues[SchemaIssue],
                    PreparedJsonArrayBuilder[SchemaIssue],
                ](prepared.value().children(count))
            )
        return Self(
            arm=Variant[
                PreparedValues[SchemaIssue],
                PreparedJsonArrayBuilder[SchemaIssue],
            ](PreparedValues[SchemaIssue](memory, count))
        )

    def append(mut self, var issue: SchemaIssue) raises MemoryError:
        if self._arm.isa[PreparedValues[SchemaIssue]]():
            self._arm[PreparedValues[SchemaIssue]].append(issue^)
        else:
            self._arm[PreparedJsonArrayBuilder[SchemaIssue]].append(issue^)

    def count(self) -> Int:
        if self._arm.isa[PreparedValues[SchemaIssue]]():
            return len(self._arm[PreparedValues[SchemaIssue]])
        return len(self._arm[PreparedJsonArrayBuilder[SchemaIssue]])

    def remove_first(mut self) -> Optional[SchemaIssue]:
        if self._arm.isa[PreparedValues[SchemaIssue]]():
            return self._arm[PreparedValues[SchemaIssue]].pop_front()
        return self._arm[PreparedJsonArrayBuilder[SchemaIssue]].remove_first()

    def into_issue(deinit self, kind: Int) -> SchemaIssue:
        if kind == SchemaIssueKind.multiple and self.count() == 1:
            var first = self.remove_first()
            return first.take()
        var issue = SchemaIssue(kind)
        if self._arm.isa[PreparedValues[SchemaIssue]]():
            var values = self._arm^.unwrap[PreparedValues[SchemaIssue]]()
            issue.with_children(values^)
        else:
            var values = (
                self._arm^.unwrap[PreparedJsonArrayBuilder[SchemaIssue]]()
            )
            issue.with_prepared_children(values^.publish())
        return issue^


def _at(
    var issue: SchemaIssue,
    index: Int,
    memory: PreparedMemory,
    selected: Optional[PreparedIssueMemory],
) -> SchemaIssue:
    if selected:
        return selected_issue_at(
            selected, issue^, IssueSegment.alternative(index)
        )
    try:
        issue.prepend_owned(IssueSegment.alternative(index), memory)
    except error:
        if physical_cause(issue):
            return issue^
        return SchemaIssue.backing(error)
    return issue^


def _zero[A: Movable & Deinitable](value: A) -> Int:
    return 0


struct AlternativesCodec[
    Cases: AlternativeCases, Select: def(Cases.Value) -> Int, mode: Int
](
    HasSchemaAst,
    JsonWritingCodec where (
        (mode == 0 and Cases.supports_validation)
        or (mode == 1 and Cases.supports_validation and Cases.supports_writing)
        or (mode == 2 and Cases.supports_writing)
    ),
    RawPureCodec,
    UnconfiguredCodec where Cases.supports_unconfigured,
    UnconfiguredValidatingCodec where (
        Cases.supports_unconfigured_validation
        and Cases.supports_unconfigured
        and Cases.supports_validation
    ),
    ValidatingCodec where Cases.supports_validation,
):
    comptime A = AnyOfValue[
        Self.Cases.Value
    ] if Self.mode == 0 else Self.Cases.Value
    comptime Encoded = JsonValue
    var cases: Self.Cases
    var select: SharedSlot[Self.Select]
    var select_decode: Int
    var memory: PreparedMemory
    var arrays: Optional[
        PreparedJsonArrayPool[AlternativeMatch[Self.Cases.Value]]
    ]
    var issues: Optional[PreparedIssueMemory]
    var validation: PreparedJsonValidationPool
    var output: PreparedJsonParserPool
    var writers: PreparedJsonWriterPool
    var _ast: SchemaAst
    var policy: ParsePolicy

    def __init__(
        out self,
        var cases: Self.Cases,
        var select: SharedSlot[Self.Select],
        select_decode: Int,
        var memory: PreparedMemory,
        var arrays: Optional[
            PreparedJsonArrayPool[AlternativeMatch[Self.Cases.Value]]
        ],
        var issues: Optional[PreparedIssueMemory],
        var validation: PreparedJsonValidationPool,
        var output: PreparedJsonParserPool,
        var writers: PreparedJsonWriterPool,
        var ast: SchemaAst,
        policy: ParsePolicy,
    ):
        self.cases = cases^
        self.select = select^
        self.select_decode = select_decode
        self.memory = memory^
        self.arrays = arrays^
        self.issues = issues^
        self.validation = validation^
        self.output = output^
        self.writers = writers^
        self._ast = ast^
        self.policy = policy

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def has_type_validator(self) -> Bool:
        return self.cases.has_validator()

    def has_writer(self) -> Bool:
        comptime if Self.mode == 0:
            return self.cases.has_validator()
        elif Self.mode == 1:
            return self.cases.has_validator() and self.cases.has_writer()
        else:
            return self.cases.has_writer()

    def try_clone(self) raises MemoryError -> Self:
        var arrays: type_of(self.arrays) = None
        var issues: Optional[PreparedIssueMemory] = None
        if self.arrays:
            arrays = self.arrays.value().try_clone()
        if self.issues:
            issues = self.issues.value().try_clone()
        return Self(
            self.cases.try_clone(),
            self.select.try_clone(),
            self.select_decode,
            self.memory.try_clone(),
            arrays^,
            issues^,
            self.validation.try_clone(),
            self.output.try_clone(),
            self.writers.try_clone(),
            self._ast.try_clone(),
            self.policy,
        )

    def _rows(self) raises SchemaIssue -> MatchValues[Self.Cases.Value]:
        try:
            if self.arrays:
                return MatchValues[Self.Cases.Value].prepared(
                    self.arrays.value(), self.cases.count()
                )
            return MatchValues[Self.Cases.Value].ordinary(
                self.memory, self.cases.count()
            )
        except error:
            raise SchemaIssue.backing(error)

    def _check(
        self, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue:
        if self.issues:
            self.validation.check_parse_limits(input, context.policy)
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

    def _errors(self, mut context: ParseContext) raises SchemaIssue -> _Errors:
        try:
            return _Errors.reserve(
                self.memory,
                min(self.cases.count(), context.policy.limits.issues),
                self.issues,
            )
        except error:
            raise SchemaIssue.backing(error)

    def _indices(self) raises SchemaIssue -> MatchIndices:
        try:
            if self.issues:
                return MatchIndices(
                    arm=Variant[PreparedValues[Int], PreparedMatchIndices](
                        self.issues.value().reserve_match_indices(
                            self.cases.count()
                        )
                    )
                )
            return MatchIndices(
                arm=Variant[PreparedValues[Int], PreparedMatchIndices](
                    PreparedValues[Int](self.memory, self.cases.count())
                )
            )
        except error:
            raise SchemaIssue.backing(error)

    def _record(
        self,
        var issue: SchemaIssue,
        index: Int,
        before: Int,
        mut errors: _Errors,
        mut context: ParseContext,
    ) raises SchemaIssue:
        var prefixed = _at(issue^, index, self.memory, self.issues)
        var scan = self.validation.scan_issue(prefixed)
        if scan.physical:
            raise scan.physical.take()
        if scan.resource:
            raise prefixed^
        context.record_precounted(before, scan.count)
        try:
            errors.append(prefixed^)
        except error:
            raise SchemaIssue.backing(error)

    def _decoded(
        self,
        input: JsonValue,
        mut context: ParseContext,
        var rows: MatchValues[Self.Cases.Value],
        var errors: _Errors,
    ) raises SchemaIssue -> MatchValues[Self.Cases.Value]:
        var initial = context.issue_used()
        for index in range(self.cases.count()):
            context.issue_available()
            var before = context.issue_used()
            var child = context.child(IssueSegment.alternative(index))
            var decoded: Optional[AlternativeMatch[Self.Cases.Value]] = None
            try:
                decoded = AlternativeMatch[Self.Cases.Value](
                    index, self.cases.decode(index, input, child)
                )
            except issue:
                self._record(issue^, index, before, errors, context)
            if decoded:
                var value = decoded.take()
                try:
                    rows.append(index, value^.into_value())
                except error:
                    raise SchemaIssue.backing(error)
        if len(rows) == 0:
            var issue = errors^.into_issue(SchemaIssueKind.no_alternative)
            var count = self.validation.scan_issue(issue).count
            context.record_precounted(initial, count)
            raise issue^
        return rows^

    def _indices_issue(
        self, rows: MatchValues[Self.Cases.Value], var indices: MatchIndices
    ) raises SchemaIssue -> SchemaIssue:
        try:
            var matches = rows.as_slice()
            for position in range(len(matches)):
                indices.append(matches[position].index)
        except error:
            raise SchemaIssue.backing(error)
        return indices^.into_issue()

    def decode(
        self, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        return self._decode_context(input, context)

    def _decode_context(
        self, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        comptime if Self.mode == 2:
            return self._decode_all(input, context)
        else:
            var owned_input: Optional[JsonValue] = None
            comptime if Self.mode == 0:
                if self.arrays:
                    try:
                        owned_input = input.try_clone()
                    except error:
                        raise SchemaIssue.backing(error)
            var indices: Optional[MatchIndices] = None
            comptime if Self.mode == 1:
                indices = self._indices()
            self._check(input, context)
            var rows = self._rows()
            var errors = self._errors(context)
            var matches = self._decoded(input, context, rows^, errors^)
            comptime if Self.mode == 0:
                if not owned_input:
                    try:
                        owned_input = input.try_clone()
                    except error:
                        raise SchemaIssue.backing(error)
                return AnyOfValue[Self.Cases.Value](
                    owned_input.take(), matches^
                )
            else:
                if len(matches) != 1:
                    raise self._indices_issue(matches, indices.take())
                var first = matches.remove_first()
                var matched = first.take()
                return matched^.into_value()

    def _decode_all(
        self, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.Cases.Value:
        self._check(input, context)
        var errors: Optional[_Errors] = None
        if context.policy.errors.accumulate:
            errors = self._errors(context)
        var initial = context.issue_used()
        var selected: Optional[AlternativeMatch[Self.Cases.Value]] = None
        for index in range(self.cases.count()):
            if context.policy.errors.accumulate:
                context.issue_available()
            var before = context.issue_used()
            var child = context.child(IssueSegment.alternative(index))
            try:
                var value = self.cases.decode(index, input, child)
                if index == self.select_decode:
                    selected = AlternativeMatch[Self.Cases.Value](index, value^)
            except issue:
                if not context.policy.errors.accumulate:
                    raise _at(issue^, index, self.memory, self.issues)
                self._record(issue^, index, before, errors.value(), context)
        if errors and errors.value().count() != 0:
            var retained_errors = errors.take()
            var issue = retained_errors^.into_issue(SchemaIssueKind.multiple)
            context.record_precounted(
                initial, self.validation.scan_issue(issue).count
            )
            raise issue^
        if not selected:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var retained = selected.take()
        return retained^.into_value()

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        return self._encode_context(value, context)

    def _encode_context(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        comptime if Self.mode == 0:
            self._check(value._input, context)
            try:
                return value._input.try_clone()
            except error:
                raise SchemaIssue.backing(error)
        elif Self.mode == 1:
            var indices = self._indices()
            var rows = self._rows()
            var errors = self._errors(context)
            var index = self.select.value()(value)
            if index < 0 or index >= self.cases.count():
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var child = context.child(IssueSegment.alternative(index))
            var encoded = self.cases.encode(index, value, child)
            self._check(encoded, context)
            var matches = self._decoded(encoded, context, rows^, errors^)
            if len(matches) != 1:
                raise self._indices_issue(matches, indices^)
            return encoded^
        else:
            var merge = admit_document(
                self.output, context.policy
            ) if self.issues else growing_document(
                self.memory, Optional(context.policy)
            )
            var root: Optional[Int] = None
            for index in range(self.cases.count()):
                var child = context.child(IssueSegment.alternative(index))
                var next: JsonValue
                try:
                    next = self.cases.encode(index, value, child)
                except issue:
                    raise _at(issue^, index, self.memory, self.issues)
                self._check(next, context)
                if root:
                    merge.merge_value(root.value(), next, self.issues)
                else:
                    root = merge.merge_root(next)
            if not root:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            return merge^.finish_merge(root.take(), self.validation)

    def _typed_indices(
        self, value: Self.Cases.Value, mut context: ParseContext
    ) raises SchemaIssue -> MatchIndices:
        var indices = self._indices()
        var errors = self._errors(context)
        var initial = context.issue_used()
        for index in range(self.cases.count()):
            context.issue_available()
            var before = context.issue_used()
            var child = context.child(IssueSegment.alternative(index))
            var valid = False
            try:
                self.cases.validate(index, value, child)
                valid = True
            except issue:
                self._record(issue^, index, before, errors, context)
            if valid:
                try:
                    indices.append(index)
                except error:
                    raise SchemaIssue.backing(error)
        if len(indices) == 0:
            var issue = errors^.into_issue(SchemaIssueKind.no_alternative)
            context.record_precounted(
                initial, self.validation.scan_issue(issue).count
            )
            raise issue^
        return indices^

    def _ambiguous(
        self, var indices: MatchIndices
    ) raises SchemaIssue -> SchemaIssue:
        return indices^.into_issue()

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        context.visit()
        self._validate_context(value, context)

    def _validate_context(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        if not self.has_type_validator():
            raise SchemaIssue(SchemaIssueKind.missing_validator)
        comptime if Self.mode == 0:
            self._check(value._input, context)
            if len(value._matches) == 0:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var matches = value._matches.as_slice()
            for position in range(len(matches)):
                ref matched = matches[position]
                if matched.index < 0 or matched.index >= self.cases.count():
                    raise SchemaIssue(SchemaIssueKind.invalid_definition)
                var child = context.child(
                    IssueSegment.alternative(matched.index)
                )
                try:
                    self.cases.validate(matched.index, matched.value, child)
                except issue:
                    raise _at(issue^, matched.index, self.memory, self.issues)
        elif Self.mode == 1:
            var indices = self._typed_indices(value, context)
            if len(indices) != 1:
                raise self._ambiguous(indices^)
            if indices.as_slice()[0] != self.select.value()(value):
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
        else:
            for index in range(self.cases.count()):
                var child = context.child(IssueSegment.alternative(index))
                try:
                    self.cases.validate(index, value, child)
                except issue:
                    raise _at(issue^, index, self.memory, self.issues)

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        if not self.has_writer():
            raise SchemaIssue(SchemaIssueKind.unsupported_representation)
        comptime if Self.mode == 0:
            check_json_limits(value._input, self.policy)
            if len(value._matches) == 0:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var matches = value._matches.as_slice()
            for position in range(len(matches)):
                ref matched = matches[position]
                try:
                    self.cases.validate_unconfigured(
                        matched.index, matched.value
                    )
                except issue:
                    raise writer.issue_at(
                        issue^, IssueSegment.alternative(matched.index)
                    )
            writer.tree(value._input)
        elif Self.mode == 1:
            var indices = self._writer_indices(value, writer)
            if len(indices) != 1:
                raise self._ambiguous(indices^)
            var selected = self.select.value()(value)
            if indices.as_slice()[0] != selected:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            self.cases.write(selected, value, writer)
        else:
            var merge = admit_document(
                self.output, self.policy
            ) if self.issues else growing_document(
                self.memory, Optional(self.policy)
            )
            var root: Optional[Int] = None
            for index in range(self.cases.count()):
                var staged = admit_document(
                    self.output, self.policy
                ) if self.issues else growing_document(
                    self.memory, Optional(self.policy)
                )
                var branch_writer: JsonWriter
                try:
                    branch_writer = self.writers.admit_buffered(writer.policy())
                except error:
                    raise SchemaIssue.backing(error)
                try:
                    self.cases.write(index, value, branch_writer)
                except issue:
                    raise writer.issue_at(
                        issue^, IssueSegment.alternative(index)
                    )
                var bytes = branch_writer^.finish_prepared()
                var next = staged^.parse_bytes(bytes.as_span())
                self._none_check(next)
                if root:
                    merge.merge_value(root.value(), next, self.issues)
                else:
                    root = merge.merge_root(next)
            if not root:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var merged = merge^.finish_merge_for_writer(root.take())
            writer.tree(merged)

    def _writer_indices(
        self, value: Self.Cases.Value, mut writer: JsonWriter
    ) raises SchemaIssue -> MatchIndices:
        var indices = self._indices()
        var errors: _Errors
        try:
            errors = _Errors.reserve(
                self.memory,
                min(self.cases.count(), self.policy.limits.issues),
                self.issues,
            )
        except error:
            raise SchemaIssue.backing(error)
        var budget = Budget.new(None, self.policy)
        var initial = budget.used()
        for index in range(self.cases.count()):
            budget.available()
            var before = budget.used()
            var valid = False
            try:
                self.cases.validate_unconfigured(index, value)
                valid = True
            except issue:
                var located = writer.issue_at(
                    issue^, IssueSegment.alternative(index)
                )
                var scan = self.validation.scan_issue(located)
                if scan.physical:
                    raise scan.physical.take()
                if scan.resource:
                    raise located^
                budget.record(before, scan.count)
                try:
                    errors.append(located^)
                except error:
                    raise SchemaIssue.backing(error)
            if valid:
                try:
                    indices.append(index)
                except error:
                    raise SchemaIssue.backing(error)
        if len(indices) == 0:
            var issue = errors^.into_issue(SchemaIssueKind.no_alternative)
            budget.record(initial, self.validation.count_issue(issue))
            raise issue^
        return indices^

    def _none_check(self, input: JsonValue) raises SchemaIssue:
        if self.issues:
            self.validation.check_parse_limits(input, self.policy)
        else:
            check_json_limits(input, self.policy)

    def _none_errors(self) raises SchemaIssue -> _Errors:
        try:
            return _Errors.reserve(
                self.memory,
                min(self.cases.count(), self.policy.limits.issues),
                self.issues,
            )
        except error:
            raise SchemaIssue.backing(error)

    def _none_record(
        self,
        var issue: SchemaIssue,
        index: Int,
        before: Int,
        mut errors: _Errors,
        mut budget: Budget,
    ) raises SchemaIssue:
        var located = _at(issue^, index, self.memory, self.issues)
        var scan = self.validation.scan_issue(located)
        if scan.physical:
            raise scan.physical.take()
        if scan.resource:
            raise located^
        budget.record(before, scan.count)
        try:
            errors.append(located^)
        except error:
            raise SchemaIssue.backing(error)

    def _none_probe(
        self,
        input: JsonValue,
        var rows: MatchValues[Self.Cases.Value],
        var errors: _Errors,
    ) raises SchemaIssue -> MatchValues[Self.Cases.Value]:
        self._none_check(input)
        var budget = Budget.new(None, self.policy)
        var initial = budget.used()
        for index in range(self.cases.count()):
            budget.available()
            var before = budget.used()
            var decoded: Optional[AlternativeMatch[Self.Cases.Value]] = None
            try:
                decoded = AlternativeMatch[Self.Cases.Value](
                    index, self.cases.decode_unconfigured(index, input)
                )
            except issue:
                self._none_record(issue^, index, before, errors, budget)
            if decoded:
                var value = decoded.take()
                try:
                    rows.append(index, value^.into_value())
                except error:
                    raise SchemaIssue.backing(error)
        if len(rows) == 0:
            var issue = errors^.into_issue(SchemaIssueKind.no_alternative)
            budget.record(initial, self.validation.count_issue(issue))
            raise issue^
        return rows^

    def decode_unconfigured(
        self, input: JsonValue
    ) raises SchemaIssue -> Self.A:
        comptime if Self.mode == 2:
            self._none_check(input)
            var errors: Optional[_Errors] = None
            if self.policy.errors.accumulate:
                errors = self._none_errors()
            var budget = Budget.new(None, self.policy)
            var initial = budget.used()
            var selected: Optional[AlternativeMatch[Self.Cases.Value]] = None
            for index in range(self.cases.count()):
                if self.policy.errors.accumulate:
                    budget.available()
                var before = budget.used()
                try:
                    var decoded = self.cases.decode_unconfigured(index, input)
                    if index == self.select_decode:
                        selected = AlternativeMatch[Self.Cases.Value](
                            index, decoded^
                        )
                except issue:
                    if not self.policy.errors.accumulate:
                        raise _at(issue^, index, self.memory, self.issues)
                    self._none_record(
                        issue^, index, before, errors.value(), budget
                    )
            if errors and errors.value().count() != 0:
                var saved = errors.take()
                var issue = saved^.into_issue(SchemaIssueKind.multiple)
                budget.record(initial, self.validation.count_issue(issue))
                raise issue^
            if not selected:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var retained = selected.take()
            return retained^.into_value()
        else:
            var owned: Optional[JsonValue] = None
            comptime if Self.mode == 0:
                if self.arrays:
                    try:
                        owned = input.try_clone()
                    except error:
                        raise SchemaIssue.backing(error)
            var indices: Optional[MatchIndices] = None
            comptime if Self.mode == 1:
                indices = self._indices()
            self._none_check(input)
            var matches = self._none_probe(
                input, self._rows(), self._none_errors()
            )
            comptime if Self.mode == 0:
                if not owned:
                    try:
                        owned = input.try_clone()
                    except error:
                        raise SchemaIssue.backing(error)
                return AnyOfValue[Self.Cases.Value](owned.take(), matches^)
            else:
                if len(matches) != 1:
                    raise self._indices_issue(matches, indices.take())
                var first = matches.remove_first()
                var value = first.take()
                return value^.into_value()

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        comptime if Self.mode == 0:
            self._none_check(value._input)
            try:
                return value._input.try_clone()
            except error:
                raise SchemaIssue.backing(error)
        elif Self.mode == 1:
            var indices = self._indices()
            var rows = self._rows()
            var errors = self._none_errors()
            var selected = self.select.value()(value)
            if selected < 0 or selected >= self.cases.count():
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var encoded = self.cases.encode_unconfigured(selected, value)
            var matches = self._none_probe(encoded, rows^, errors^)
            if len(matches) != 1:
                raise self._indices_issue(matches, indices^)
            return encoded^
        else:
            var merge = admit_document(
                self.output, self.policy
            ) if self.issues else growing_document(
                self.memory, Optional(self.policy)
            )
            var root: Optional[Int] = None
            for index in range(self.cases.count()):
                var next: JsonValue
                try:
                    next = self.cases.encode_unconfigured(index, value)
                except issue:
                    raise _at(issue^, index, self.memory, self.issues)
                self._none_check(next)
                if root:
                    merge.merge_value(root.value(), next, self.issues)
                else:
                    root = merge.merge_root(next)
            if not root:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            return merge^.finish_merge(root.take(), self.validation)

    def _none_indices(
        self, value: Self.Cases.Value
    ) raises SchemaIssue -> MatchIndices:
        var indices = self._indices()
        var errors = self._none_errors()
        var budget = Budget.new(None, self.policy)
        var initial = budget.used()
        for index in range(self.cases.count()):
            budget.available()
            var before = budget.used()
            var valid = False
            try:
                self.cases.validate_unconfigured(index, value)
                valid = True
            except issue:
                self._none_record(issue^, index, before, errors, budget)
            if valid:
                try:
                    indices.append(index)
                except error:
                    raise SchemaIssue.backing(error)
        if len(indices) == 0:
            var issue = errors^.into_issue(SchemaIssueKind.no_alternative)
            budget.record(initial, self.validation.count_issue(issue))
            raise issue^
        return indices^

    def validate_unconfigured(self, value: Self.A) raises SchemaIssue:
        if not self.has_type_validator():
            raise SchemaIssue(SchemaIssueKind.missing_validator)
        comptime if Self.mode == 0:
            self._none_check(value._input)
            if len(value._matches) == 0:
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
            var matches = value._matches.as_slice()
            for position in range(len(matches)):
                ref matched = matches[position]
                try:
                    self.cases.validate_unconfigured(
                        matched.index, matched.value
                    )
                except issue:
                    raise _at(issue^, matched.index, self.memory, self.issues)
        elif Self.mode == 1:
            var indices = self._none_indices(value)
            if len(indices) != 1:
                raise indices^.into_issue()
            if indices.as_slice()[0] != self.select.value()(value):
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
        else:
            for index in range(self.cases.count()):
                try:
                    self.cases.validate_unconfigured(index, value)
                except issue:
                    raise _at(issue^, index, self.memory, self.issues)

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
struct AlternativeResources[A: Movable & Deinitable](Movable):
    var memory: PreparedMemory
    var output: PreparedJsonParserPool
    var writers: PreparedJsonWriterPool
    var validation: PreparedJsonValidationPool
    var arrays: Optional[PreparedJsonArrayPool[AlternativeMatch[Self.A]]]
    var issues: Optional[PreparedIssueMemory]


def _definition_name(
    text: StringSpan, memory: PreparedMemory
) raises SchemaIssue -> SchemaText:
    try:
        return SchemaText.from_text(text, memory)
    except error:
        raise SchemaIssue.backing(error)


def _make[
    mode: Int, Cases: AlternativeCases, Select: def(Cases.Value) -> Int
](
    var cases: Cases,
    var select: Select,
    select_decode: Int,
    policy: ParsePolicy,
    resources: AlternativeResources[Cases.Value],
    prepared: Bool,
) raises SchemaIssue -> AlternativesCodec[Cases, Select, mode]:
    if (
        cases.count() == 0
        or cases.count() > policy.limits.collection
        or (mode == 2 and (select_decode < 0 or select_decode >= cases.count()))
    ):
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    if prepared and (
        not resources.issues or (mode != 2 and not resources.arrays)
    ):
        raise SchemaIssue(SchemaIssueKind.invalid_definition)
    var shape: SchemaShape
    comptime if mode == 2:
        var opaque = SchemaAst.new(SchemaShape.opaque(), resources.memory)
        shape = SchemaShape.checked(
            opaque^,
            _definition_name("allOf", resources.memory),
            resources.memory,
        )
    else:
        var children: PreparedValues[SchemaProperty]
        try:
            children = PreparedValues[SchemaProperty](
                resources.memory, cases.count()
            )
        except error:
            raise SchemaIssue.backing(error)
        cases.ast_children(children)
        var sum_shape = SchemaShape.sum(children^)
        comptime if mode == 1:
            var ast = SchemaAst.new(sum_shape^, resources.memory)
            shape = SchemaShape.checked(
                ast^,
                _definition_name("oneOf", resources.memory),
                resources.memory,
            )
        else:
            shape = sum_shape^
    var ast = SchemaAst.new(shape^, resources.memory)
    try:
        var selector = (
            resources.memory.reserve[Select]().initialize(select^).share()
        )
        var arrays: Optional[
            PreparedJsonArrayPool[AlternativeMatch[Cases.Value]]
        ] = None
        var issues: Optional[PreparedIssueMemory] = None
        if prepared and resources.arrays:
            arrays = resources.arrays.value().try_clone()
        if prepared and resources.issues:
            issues = resources.issues.value().try_clone()
        return AlternativesCodec[Cases, Select, mode](
            cases^,
            selector^,
            select_decode,
            resources.memory.try_clone(),
            arrays^,
            issues^,
            resources.validation.try_clone(),
            resources.output.try_clone(),
            resources.writers.try_clone(),
            ast^,
            policy,
        )
    except error:
        raise SchemaIssue.backing(error)


def json_any_of[
    Cases: AlternativeCases
](
    var cases: Cases,
    policy: ParsePolicy,
    resources: AlternativeResources[Cases.Value],
) raises SchemaIssue -> AlternativesCodec[
    Cases, type_of(_zero[Cases.Value]), 0
]:
    return _make[0](cases^, _zero[Cases.Value], 0, policy, resources, False)


def json_prepared_any_of[
    Cases: AlternativeCases
](
    var cases: Cases,
    policy: ParsePolicy,
    resources: AlternativeResources[Cases.Value],
) raises SchemaIssue -> AlternativesCodec[
    Cases, type_of(_zero[Cases.Value]), 0
]:
    return _make[0](cases^, _zero[Cases.Value], 0, policy, resources, True)


def json_one_of[
    Cases: AlternativeCases, Select: def(Cases.Value) -> Int
](
    var cases: Cases,
    var select: Select,
    policy: ParsePolicy,
    resources: AlternativeResources[Cases.Value],
) raises SchemaIssue -> AlternativesCodec[Cases, Select, 1]:
    return _make[1](cases^, select^, 0, policy, resources, False)


def json_prepared_one_of[
    Cases: AlternativeCases, Select: def(Cases.Value) -> Int
](
    var cases: Cases,
    var select: Select,
    policy: ParsePolicy,
    resources: AlternativeResources[Cases.Value],
) raises SchemaIssue -> AlternativesCodec[Cases, Select, 1]:
    return _make[1](cases^, select^, 0, policy, resources, True)


def json_all_of[
    Cases: AlternativeCases
](
    var cases: Cases,
    select_decode: Int,
    policy: ParsePolicy,
    resources: AlternativeResources[Cases.Value],
) raises SchemaIssue -> AlternativesCodec[
    Cases, type_of(_zero[Cases.Value]), 2
]:
    return _make[2](
        cases^, _zero[Cases.Value], select_decode, policy, resources, False
    )


def json_prepared_all_of[
    Cases: AlternativeCases
](
    var cases: Cases,
    select_decode: Int,
    policy: ParsePolicy,
    resources: AlternativeResources[Cases.Value],
) raises SchemaIssue -> AlternativesCodec[
    Cases, type_of(_zero[Cases.Value]), 2
]:
    return _make[2](
        cases^, _zero[Cases.Value], select_decode, policy, resources, True
    )


from ..codec_parts.boxed import BoxedPureCodec


@fieldwise_init
struct RuntimeAlternatives[A: Movable & Deinitable](AlternativeCases):
    """Runtime-length heterogeneous descriptors retain exact typed A/JSON roles.
    """

    comptime Value = Self.A
    comptime supports_validation = False
    comptime supports_writing = False
    comptime supports_unconfigured = True
    comptime supports_unconfigured_validation = False
    var _rows: SharedSlot[PreparedValues[BoxedPureCodec[Self.A, JsonValue]]]

    def count(self) -> Int:
        return len(self._rows.value())

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._rows.try_clone())

    def _codec(
        self, index: Int
    ) raises SchemaIssue -> Pointer[
        BoxedPureCodec[Self.A, JsonValue], origin_of(self)
    ]:
        if index < 0 or index >= self.count():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var rows = self._rows.value().as_span()
        return Pointer[BoxedPureCodec[Self.A, JsonValue], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=rows[index]))
        )

    def has_validator(self) -> Bool:
        var rows = self._rows.value().as_span()
        for index in range(len(rows)):
            if not rows[index].has_type_validator():
                return False
        return True

    def has_writer(self) -> Bool:
        var rows = self._rows.value().as_span()
        for index in range(len(rows)):
            if not rows[index].has_writer():
                return False
        return True

    def decode(
        self, index: Int, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        return self._codec(index)[].decode(input, context)

    def encode(
        self, index: Int, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        return self._codec(index)[].encode(value, context)

    def decode_unconfigured(
        self, index: Int, input: JsonValue
    ) raises SchemaIssue -> Self.A:
        return self._codec(index)[].decode_unconfigured(input)

    def encode_unconfigured(
        self, index: Int, value: Self.A
    ) raises SchemaIssue -> JsonValue:
        return self._codec(index)[].encode_unconfigured(value)

    def validate(
        self, index: Int, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        self._codec(index)[].validate_ref(value, context)

    def validate_unconfigured(
        self, index: Int, value: Self.A
    ) raises SchemaIssue:
        var context: Optional[ParseContext] = None
        self._codec(index)[].validate_in_ref(value, context)

    def write(
        self, index: Int, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        self._codec(index)[].write_json_ref(value, writer)

    def ast_children(
        self, mut children: PreparedValues[SchemaProperty]
    ) raises SchemaIssue:
        var rows = self._rows.value().as_span()
        for index in range(len(rows)):
            try:
                children.append(
                    SchemaProperty.child(rows[index].ast().try_clone())
                )
            except error:
                raise SchemaIssue.backing(error)


def alternative_list[
    A: Movable & Deinitable
](
    var values: PreparedValues[BoxedPureCodec[A, JsonValue]],
    memory: PreparedMemory,
) raises MemoryError -> RuntimeAlternatives[A]:
    return RuntimeAlternatives[A](
        memory.reserve[PreparedValues[BoxedPureCodec[A, JsonValue]]]()
        .initialize(values^)
        .share()
    )
