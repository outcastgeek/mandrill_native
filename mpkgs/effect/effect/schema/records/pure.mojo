"""Typed borrowed record fields, with explicit backing for every retained owner."""
from ..codec import (
    ReusablePureCodec,
    RawPureCodec,
    ValidatingCodec,
    WritingCodec,
    JsonWritingCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec,
)
from ..owned_writer import JsonWriter
from std.collections.string import StringSpan
from ..ast import HasSchemaAst, SchemaAst, SchemaShape, SchemaProperty
from ..json import (
    JsonValue,
    PreparedJsonString,
    PreparedJsonParserPool,
    ValueKind,
    _equal,
)
from ..document import PreparedJsonDocument
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind, IssueSegment
from ..issue_memory import PreparedIssueMemory
from ..issue_accumulator import PreparedIssueAccumulator
from ..validation_pool import PreparedJsonValidationPool, physical_cause
from ..prepared_array import PreparedJsonArrayPool
from ...encoding.bytes import (
    PreparedBytePool,
    PreparedBytes,
    SharedPreparedBytes,
)
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.storage import SharedSlot
from ...memory.buffer import PreparedValues
from std.utils import Variant
from ..strings import SchemaString


from .resources import RecordResources, RecordAccumulator


struct RecordName(Movable):
    var _arm: Variant[StaticString, PreparedJsonString, SchemaString]

    @staticmethod
    def literal(name: StaticString) -> Self:
        return Self(
            Variant[StaticString, PreparedJsonString, SchemaString](name)
        )

    @staticmethod
    def owned(var name: PreparedJsonString) -> Self:
        return Self(
            Variant[StaticString, PreparedJsonString, SchemaString](name^)
        )

    @staticmethod
    def owned_string(var name: SchemaString) -> Self:
        return Self(
            Variant[StaticString, PreparedJsonString, SchemaString](name^)
        )

    def __init__(
        out self,
        var arm: Variant[StaticString, PreparedJsonString, SchemaString],
    ):
        self._arm = arm^

    def bytes(
        self,
    ) raises SchemaIssue -> Span[mut=False, UInt8, origin_of(self)]:
        if self._arm.isa[PreparedJsonString]():
            var text = self._arm[PreparedJsonString].as_span()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(text.unsafe_ptr())
                ),
                length=len(text),
            )
        if self._arm.isa[SchemaString]():
            var text = self._arm[SchemaString].as_span()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(text.unsafe_ptr())
                ),
                length=len(text),
            )
        var literal = self._arm[StaticString].as_bytes()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(literal.unsafe_ptr())
            ),
            length=len(literal),
        )

    def try_clone(self) raises MemoryError -> Self:
        if self._arm.isa[PreparedJsonString]():
            return Self.owned(self._arm[PreparedJsonString].try_clone())
        if self._arm.isa[SchemaString]():
            return Self.owned_string(self._arm[SchemaString].try_clone())
        return Self.literal(self._arm[StaticString])

    def segment(
        self, resources: RecordResources
    ) raises SchemaIssue -> IssueSegment:
        var name = self.bytes()
        return resources.field(name)

    def locate(
        self, var issue: SchemaIssue, resources: RecordResources
    ) raises SchemaIssue -> SchemaIssue:
        return resources.prefix(issue^, self.bytes())


trait RecordGetter(Deinitable, Movable):
    """A genuine borrow of a field in the supplied parent; no payload copy."""

    comptime Record: Movable & Deinitable
    comptime Field: Movable & Deinitable

    def get[
        origin: ImmOrigin
    ](self, value: Pointer[Self.Record, origin]) -> Pointer[Self.Field, origin]:
        ...


@fieldwise_init
struct RecordUnit(Movable):
    pass


def _required_missing[
    A: Movable & Deinitable
](capture: RecordUnit) -> Optional[A]:
    return None


def _never_omit[A: Movable & Deinitable](capture: RecordUnit, value: A) -> Bool:
    return False


def _optional_missing[
    A: Movable & Deinitable, F: def() -> A
](capture: F) -> Optional[A]:
    return capture()


def _optional_omit[
    A: Movable & Deinitable, F: def(A) -> Bool
](capture: F, value: A) -> Bool:
    return capture(value)


trait RecordFields(Deinitable, Movable):
    comptime Record: Movable & Deinitable
    comptime Values: Movable & Deinitable
    comptime supports_validation: Bool
    comptime supports_writing: Bool
    comptime supports_unconfigured: Bool
    comptime supports_unconfigured_validation: Bool
    comptime supports_json_writing: Bool

    @staticmethod
    def contains_static[name: StaticString]() -> Bool:
        ...

    def count(self) -> Int:
        ...

    def contains(
        self, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Bool:
        ...

    def properties(
        self,
        mut values: PreparedValues[SchemaProperty],
        resources: RecordResources,
    ) raises SchemaIssue:
        ...

    def decode_fields(
        self,
        value: JsonValue,
        mut context: Optional[ParseContext],
        mut issues: RecordAccumulator,
        resources: RecordResources,
    ) raises SchemaIssue -> Optional[Self.Values]:
        ...

    def encode_fields(
        self,
        value: Self.Record,
        mut output: PreparedJsonDocument,
        root: Int,
        mut context: Optional[ParseContext],
        resources: RecordResources,
    ) raises SchemaIssue:
        ...

    def validator_available(self) -> Bool:
        ...

    def validate_fields(
        self,
        value: Self.Record,
        mut context: Optional[ParseContext],
        resources: RecordResources,
    ) raises SchemaIssue:
        ...

    def writer_available(self) -> Bool:
        ...

    def write_fields(
        self,
        value: Self.Record,
        mut output: PreparedBytes,
        mut first: Bool,
        mut context: Optional[ParseContext],
        resources: RecordResources,
    ) raises SchemaIssue:
        ...

    def write_json_fields(
        self,
        value: Self.Record,
        mut writer: JsonWriter,
        resources: RecordResources,
    ) raises SchemaIssue:
        ...


@fieldwise_init
struct RecordNil[T: Movable & Deinitable](RecordFields):
    comptime Record = Self.T
    comptime Values = RecordUnit
    comptime supports_validation = True
    comptime supports_writing = True
    comptime supports_unconfigured = True
    comptime supports_unconfigured_validation = True
    comptime supports_json_writing = True

    @staticmethod
    def contains_static[name: StaticString]() -> Bool:
        return False

    def try_clone(self) raises MemoryError -> Self:
        return Self()

    def count(self) -> Int:
        return 0

    def contains(
        self, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Bool:
        return False

    def properties(
        self,
        mut values: PreparedValues[SchemaProperty],
        resources: RecordResources,
    ) raises SchemaIssue:
        pass

    def decode_fields(
        self,
        value: JsonValue,
        mut context: Optional[ParseContext],
        mut issues: RecordAccumulator,
        resources: RecordResources,
    ) raises SchemaIssue -> Optional[RecordUnit]:
        return RecordUnit()

    def encode_fields(
        self,
        value: Self.T,
        mut output: PreparedJsonDocument,
        root: Int,
        mut context: Optional[ParseContext],
        resources: RecordResources,
    ) raises SchemaIssue:
        pass

    def validator_available(self) -> Bool:
        return True

    def validate_fields(
        self,
        value: Self.T,
        mut context: Optional[ParseContext],
        resources: RecordResources,
    ) raises SchemaIssue:
        pass

    def writer_available(self) -> Bool:
        return True

    def write_fields(
        self,
        value: Self.T,
        mut output: PreparedBytes,
        mut first: Bool,
        mut context: Optional[ParseContext],
        resources: RecordResources,
    ) raises SchemaIssue:
        pass

    def write_json_fields(
        self, value: Self.T, mut writer: JsonWriter, resources: RecordResources
    ) raises SchemaIssue:
        pass


def _append(
    mut output: PreparedBytes,
    text: Span[mut=False, UInt8, _],
    context: ParseContext,
) raises SchemaIssue:
    if len(text) > context.policy.limits.bytes - len(output):
        raise SchemaIssue(
            SchemaIssueKind.byte_limit,
            0,
            context.policy.limits.bytes,
            len(output) + len(text),
        )
    try:
        output.extend(text)
    except error:
        raise SchemaIssue.backing(error)


def _quote(
    mut output: PreparedBytes,
    text: Span[mut=False, UInt8, _],
    context: ParseContext,
) raises SchemaIssue:
    _append(output, '"'.as_bytes(), context)
    comptime digits: StaticString = "0123456789abcdef"
    for byte in text:
        if byte == 34 or byte == 92:
            _append(output, "\\".as_bytes(), context)
            var escaped = byte
            _append(
                output, Span(unsafe_ptr=Pointer(to=escaped), length=1), context
            )
        elif byte < 32:
            _append(output, "\\u00".as_bytes(), context)
            var high = digits.as_bytes()[Int(byte) >> 4]
            var low = digits.as_bytes()[Int(byte) & 15]
            _append(
                output, Span(unsafe_ptr=Pointer(to=high), length=1), context
            )
            _append(output, Span(unsafe_ptr=Pointer(to=low), length=1), context)
        else:
            var original = byte
            _append(
                output, Span(unsafe_ptr=Pointer(to=original), length=1), context
            )
    _append(output, '"'.as_bytes(), context)


def _child_context(
    context: Optional[ParseContext],
    name: RecordName,
    resources: RecordResources,
) raises SchemaIssue -> Optional[ParseContext]:
    if context:
        return context.value().child(name.segment(resources))
    return None


@fieldwise_init
struct RecordField[
    C: ReusablePureCodec & HasSchemaAst,
    G: RecordGetter,
    Rest: RecordFields,
    Missing: Movable & Deinitable,
    Omit: Movable & Deinitable,
    required: Bool,
    invoke_missing: def(Missing) thin -> Optional[C.A],
    invoke_omit: def(Omit, C.A) thin -> Bool,
    static_name: StaticString = "",
](RecordFields):
    comptime Record = Self.G.Record
    comptime Values = Tuple[Self.C.A, Self.Rest.Values]
    comptime supports_validation = conforms_to(
        Self.C, ValidatingCodec
    ) and Self.Rest.supports_validation
    comptime supports_writing = conforms_to(
        Self.C, WritingCodec
    ) and Self.Rest.supports_writing
    comptime supports_unconfigured = conforms_to(
        Self.C, UnconfiguredCodec
    ) and Self.Rest.supports_unconfigured
    comptime supports_unconfigured_validation = conforms_to(
        Self.C, UnconfiguredValidatingCodec
    ) and Self.Rest.supports_unconfigured_validation
    comptime supports_json_writing = conforms_to(
        Self.C, JsonWritingCodec
    ) and Self.Rest.supports_json_writing

    @staticmethod
    def contains_static[name: StaticString]() -> Bool:
        return (
            Self.static_name.byte_length() > 0 and Self.static_name == name
        ) or Self.Rest.contains_static[name]()

    var name: RecordName
    var codec: Self.C
    var getter: Self.G
    var missing: Self.Missing
    var omit: Self.Omit
    var pure_default: Optional[JsonValue]
    var rest: Self.Rest

    def omitted(self, value: Self.C.A) -> Bool:
        return Self.invoke_omit(self.omit, value)

    def count(self) -> Int:
        return 1 + self.rest.count()

    def contains(
        self, name: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Bool:
        return _equal(self.name.bytes(), name) or self.rest.contains(name)

    def properties(
        self,
        mut values: PreparedValues[SchemaProperty],
        resources: RecordResources,
    ) raises SchemaIssue:
        comptime assert (
            Self.G.Field == Self.C.A
        ), "getter must borrow the child codec's exact value type"
        comptime assert (
            Self.Rest.Record == Self.Record
        ), "record fields must borrow the same parent type"
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "record child must use the JSON representation"
        var field_name = self.name.bytes()
        var default: Optional[JsonValue] = None
        var ast: SchemaAst
        try:
            if self.pure_default:
                default = self.pure_default.value().try_clone()
            ast = self.codec.ast().try_clone()
        except error:
            raise SchemaIssue.backing(error)
        var property = resources.property(
            field_name, ast^, Self.required, default^
        )
        try:
            values.append(property^)
        except error:
            raise SchemaIssue.backing(error)
        self.rest.properties(values, resources)

    def decode_fields(
        self,
        input: JsonValue,
        mut context: Optional[ParseContext],
        mut issues: RecordAccumulator,
        resources: RecordResources,
    ) raises SchemaIssue -> Optional[Self.Values]:
        comptime assert Self.C.Encoded == JsonValue
        if issues.is_stopped():
            return None
        var field: Optional[Self.C.A] = None
        try:
            var encoded = input.field(self.name.bytes())
            if encoded:
                var child = _child_context(context, self.name, resources)
                field = self.codec.decode_in_ref(
                    rebind[Self.C.Encoded](encoded.value()), child
                )
            else:
                comptime if Self.required:
                    var issue = SchemaIssue(SchemaIssueKind.missing_field)
                    issue.detail = self.name.segment(resources)
                    raise issue^
                else:
                    field = Self.invoke_missing(self.missing)
                    if not field:
                        raise SchemaIssue(SchemaIssueKind.invalid_definition)
                    if self.pure_default:
                        var child = _child_context(
                            context, self.name, resources
                        )
                        self.codec.validate_in_ref(field.value(), child)
        except issue:
            issues.record(self.name.locate(issue^, resources))
        if issues.is_stopped():
            return None
        var rest = self.rest.decode_fields(input, context, issues, resources)
        if not field or not rest:
            return None
        return (field.take(), rest.take())

    def encode_fields(
        self,
        value: Self.Record,
        mut output: PreparedJsonDocument,
        root: Int,
        mut context: Optional[ParseContext],
        resources: RecordResources,
    ) raises SchemaIssue:
        comptime assert Self.C.Encoded == JsonValue
        comptime assert Self.G.Field == Self.C.A
        comptime assert Self.Rest.Record == Self.Record
        var field = self.getter.get(Pointer(to=value))
        if not self.omitted(rebind[Self.C.A](field[])):
            try:
                var child = _child_context(context, self.name, resources)
                var encoded = self.codec.encode_in_ref(
                    rebind[Self.C.A](field[]), child
                )
                var node = output.copy_value(rebind[JsonValue](encoded), 2)
                output.append(root, node, self.name.bytes())
            except issue:
                raise self.name.locate(issue^, resources)
        self.rest.encode_fields(
            rebind[Self.Rest.Record](value), output, root, context, resources
        )

    def validator_available(self) -> Bool:
        return (
            self.codec.has_type_validator() and self.rest.validator_available()
        )

    def validate_fields(
        self,
        value: Self.Record,
        mut context: Optional[ParseContext],
        resources: RecordResources,
    ) raises SchemaIssue:
        comptime assert Self.G.Field == Self.C.A
        comptime assert Self.Rest.Record == Self.Record
        var field = self.getter.get(Pointer(to=value))
        if not self.omitted(rebind[Self.C.A](field[])):
            try:
                var child = _child_context(context, self.name, resources)
                self.codec.validate_in_ref(rebind[Self.C.A](field[]), child)
            except issue:
                raise self.name.locate(issue^, resources)
        self.rest.validate_fields(
            rebind[Self.Rest.Record](value), context, resources
        )

    def writer_available(self) -> Bool:
        return self.codec.has_writer() and self.rest.writer_available()

    def write_fields(
        self,
        value: Self.Record,
        mut output: PreparedBytes,
        mut first: Bool,
        mut context: Optional[ParseContext],
        resources: RecordResources,
    ) raises SchemaIssue:
        comptime assert Self.G.Field == Self.C.A
        comptime assert Self.Rest.Record == Self.Record
        comptime if conforms_to(Self.C, WritingCodec):
            if not context:
                raise SchemaIssue(SchemaIssueKind.unsupported_representation)
            var field = self.getter.get(Pointer(to=value))
            if not self.omitted(rebind[Self.C.A](field[])):
                if not first:
                    _append(output, ",".as_bytes(), context.value())
                first = False
                _quote(output, self.name.bytes(), context.value())
                _append(output, ":".as_bytes(), context.value())
                try:
                    var child = _child_context(context, self.name, resources)
                    self.codec.write(
                        rebind[Self.C.A](field[]), output, child.value()
                    )
                except issue:
                    raise self.name.locate(issue^, resources)
            self.rest.write_fields(
                rebind[Self.Rest.Record](value),
                output,
                first,
                context,
                resources,
            )
        else:
            raise SchemaIssue(SchemaIssueKind.missing_writer)

    def write_json_fields(
        self,
        value: Self.Record,
        mut writer: JsonWriter,
        resources: RecordResources,
    ) raises SchemaIssue:
        comptime assert Self.G.Field == Self.C.A
        comptime assert Self.Rest.Record == Self.Record
        var field = self.getter.get(Pointer(to=value))
        if not self.omitted(rebind[Self.C.A](field[])):
            writer.property(StringSpan(unsafe_from_utf8=self.name.bytes()))
            try:
                self.codec.write_json_ref(rebind[Self.C.A](field[]), writer)
            except issue:
                var segment = self.name.segment(resources)
                raise writer.issue_at(issue^, segment^)
        self.rest.write_json_fields(
            rebind[Self.Rest.Record](value), writer, resources
        )


@fieldwise_init
struct RecordCodec[F: RecordFields, K: def(var F.Values) -> F.Record](
    HasSchemaAst,
    JsonWritingCodec where F.supports_json_writing,
    RawPureCodec,
    UnconfiguredCodec where F.supports_unconfigured,
    UnconfiguredValidatingCodec where (
        F.supports_validation
        and F.supports_unconfigured
        and F.supports_unconfigured_validation
    ),
    ValidatingCodec where F.supports_validation,
    WritingCodec where F.supports_writing,
):
    comptime A = Self.F.Record
    comptime Encoded = JsonValue
    var _fields: SharedSlot[Self.F]
    var _construct: SharedSlot[Self.K]
    var _resources: RecordResources
    var _ast: SchemaAst
    var _policy: ParsePolicy

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._fields.try_clone(),
            self._construct.try_clone(),
            self._resources.try_clone(),
            self._ast.try_clone(),
            self._policy,
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

    def decode(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.A:
        context.visit()
        var selected: Optional[ParseContext] = None
        try:
            selected = context.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        return self.decode_callback_ref(value, selected)

    def decode_unconfigured(
        self, value: JsonValue
    ) raises SchemaIssue -> Self.A where Self.F.supports_unconfigured:
        var context: Optional[ParseContext] = None
        return self.decode_callback_ref(value, context)

    def decode_callback_ref(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        var active = self._policy
        if context:
            active = context.value().policy
        self._resources.check_limits(value, active)
        if value.kind() != ValueKind.object:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.object, value.kind()
            )
        active.unknown_fields = self._policy.unknown_fields
        var issues: RecordAccumulator
        try:
            issues = self._resources.accumulator(active)
            if (
                self._resources.requires_unknown_overflow()
                and active.unknown_fields.rejects
                and active.errors.accumulate
            ):
                if active.limits.issues == Int.max:
                    raise MemoryError(MemoryError.ArithmeticOverflow)
                issues.require_entries(active.limits.issues + 1)
        except error:
            raise SchemaIssue.backing(error)
        if active.unknown_fields.rejects:
            var cursor = value.view().first_child()
            while cursor:
                var field = cursor.value()
                var name = field.member_name()
                if not self._fields.value().contains(name):
                    var issue: SchemaIssue
                    issue = self._resources.unknown(name)
                    issues.record_unknown(issue^)
                    if issues.unknown_stopped():
                        break
                cursor = field.next_sibling()
        issues.begin_fields()
        var decoded = self._fields.value().decode_fields(
            value, context, issues, self._resources
        )
        var failure = issues^.finish()
        if failure:
            raise failure.take()
        if not decoded:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return self._construct.value()(decoded.take())

    def encode(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        context.visit()
        var selected: Optional[ParseContext] = None
        try:
            selected = context.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        return self.encode_callback_ref(value, selected)

    def encode_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue -> JsonValue where Self.F.supports_unconfigured:
        var context: Optional[ParseContext] = None
        return self.encode_callback_ref(value, context)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        var policy = self._policy
        if context:
            policy = context.value().policy
        var output = self._resources.admit_document(policy)
        var root = output.make(ValueKind.object, 1, "".as_bytes())
        self._fields.value().encode_fields(
            value, output, root, context, self._resources
        )
        var result = output^.finish(root)
        self._resources.check_limits(result, policy)
        return result^

    def validate(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue where Self.F.supports_validation:
        self.validate_ref(value, context)

    def has_type_validator(self) -> Bool:
        return self._fields.value().validator_available()

    def has_writer(self) -> Bool:
        return self._fields.value().writer_available()

    def validate_ref(
        self, value: Self.A, mut context: ParseContext
    ) raises SchemaIssue:
        var selected: Optional[ParseContext] = None
        try:
            selected = context.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        self.validate_in_ref(value, selected)

    def validate_in_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if context:
            context.value().visit()
        self.validate_callback_ref(value, context)

    def validate_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        if not self.has_type_validator():
            raise SchemaIssue(SchemaIssueKind.missing_validator)
        self._fields.value().validate_fields(value, context, self._resources)

    def validate_unconfigured(
        self, value: Self.A
    ) raises SchemaIssue where (
        Self.F.supports_validation
        and Self.F.supports_unconfigured
        and Self.F.supports_unconfigured_validation
    ):
        var context: Optional[ParseContext] = None
        self.validate_in_ref(value, context)

    def write_raw_ref(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue:
        if not self.has_writer():
            raise SchemaIssue(SchemaIssueKind.unsupported_representation)
        writer.begin_object()
        self._fields.value().write_json_fields(value, writer, self._resources)
        writer.end_object()

    def write_into(
        self, value: Self.A, mut writer: JsonWriter
    ) raises SchemaIssue where Self.F.supports_json_writing:
        self.write_raw_ref(value, writer)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue where Self.F.supports_writing:
        context.visit()
        var start = len(output)
        try:
            _append(output, "{".as_bytes(), context)
            var first = True
            var selected: Optional[ParseContext] = None
            try:
                selected = context.try_clone()
            except error:
                raise SchemaIssue.backing(error)
            self._fields.value().write_fields(
                value, output, first, selected, self._resources
            )
            _append(output, "}".as_bytes(), context)
        except issue:
            try:
                output.truncate(start)
            except error:
                raise SchemaIssue.backing(error)
            raise issue^


@fieldwise_init
struct RecordBuilder[
    T: Movable & Deinitable, Fields: RecordFields = RecordNil[T]
](Movable):
    var fields: Self.Fields

    @staticmethod
    def new() -> RecordBuilder[Self.T, RecordNil[Self.T]]:
        return RecordBuilder[Self.T, RecordNil[Self.T]](RecordNil[Self.T]())

    def field[
        name: StaticString, C: ReusablePureCodec & HasSchemaAst, G: RecordGetter
    ](deinit self, var getter: G, var codec: C) -> RecordBuilder[
        Self.T,
        RecordField[
            C,
            G,
            Self.Fields,
            RecordUnit,
            RecordUnit,
            True,
            _required_missing[C.A],
            _never_omit[C.A],
            name,
        ],
    ]:
        comptime assert (
            G.Record == Self.T
        ), "field getter must borrow this record type"
        comptime assert (
            G.Field == C.A
        ), "field getter must borrow the exact decoded field type"
        comptime assert name.byte_length() > 0, "field names must be nonempty"
        comptime assert not Self.Fields.contains_static[
            name
        ](), "duplicate static record field"
        comptime F = RecordField[
            C,
            G,
            Self.Fields,
            RecordUnit,
            RecordUnit,
            True,
            _required_missing[C.A],
            _never_omit[C.A],
            name,
        ]
        return RecordBuilder[Self.T, F](
            F(
                RecordName.literal(name),
                codec^,
                getter^,
                RecordUnit(),
                RecordUnit(),
                None,
                self.fields^,
            )
        )

    def field_named[
        C: ReusablePureCodec & HasSchemaAst, G: RecordGetter
    ](
        deinit self, var name: RecordName, var getter: G, var codec: C
    ) -> RecordBuilder[
        Self.T,
        RecordField[
            C,
            G,
            Self.Fields,
            RecordUnit,
            RecordUnit,
            True,
            _required_missing[C.A],
            _never_omit[C.A],
        ],
    ]:
        comptime assert (
            G.Record == Self.T
        ), "field getter must borrow this record type"
        comptime assert (
            G.Field == C.A
        ), "field getter must borrow the exact decoded field type"
        comptime F = RecordField[
            C,
            G,
            Self.Fields,
            RecordUnit,
            RecordUnit,
            True,
            _required_missing[C.A],
            _never_omit[C.A],
        ]
        return RecordBuilder[Self.T, F](
            F(
                name^,
                codec^,
                getter^,
                RecordUnit(),
                RecordUnit(),
                None,
                self.fields^,
            )
        )

    def optional[
        name: StaticString,
        C: ReusablePureCodec & HasSchemaAst,
        G: RecordGetter,
        Missing: def() -> C.A,
        Omit: def(C.A) -> Bool,
    ](
        deinit self,
        var getter: G,
        var codec: C,
        var missing: Missing,
        var omit: Omit,
    ) -> RecordBuilder[
        Self.T,
        RecordField[
            C,
            G,
            Self.Fields,
            Missing,
            Omit,
            False,
            _optional_missing[C.A, Missing],
            _optional_omit[C.A, Omit],
            name,
        ],
    ]:
        comptime assert G.Record == Self.T
        comptime assert G.Field == C.A
        comptime assert name.byte_length() > 0, "field names must be nonempty"
        comptime assert not Self.Fields.contains_static[
            name
        ](), "duplicate static record field"
        comptime F = RecordField[
            C,
            G,
            Self.Fields,
            Missing,
            Omit,
            False,
            _optional_missing[C.A, Missing],
            _optional_omit[C.A, Omit],
            name,
        ]
        return RecordBuilder[Self.T, F](
            F(
                RecordName.literal(name),
                codec^,
                getter^,
                missing^,
                omit^,
                None,
                self.fields^,
            )
        )

    def optional_with_default[
        name: StaticString,
        C: ReusablePureCodec & HasSchemaAst,
        G: RecordGetter,
        Missing: def() -> C.A,
        Omit: def(C.A) -> Bool,
    ](
        deinit self,
        var getter: G,
        var codec: C,
        var missing: Missing,
        var omit: Omit,
        var pure_default: JsonValue,
    ) -> RecordBuilder[
        Self.T,
        RecordField[
            C,
            G,
            Self.Fields,
            Missing,
            Omit,
            False,
            _optional_missing[C.A, Missing],
            _optional_omit[C.A, Omit],
            name,
        ],
    ]:
        comptime assert G.Record == Self.T
        comptime assert G.Field == C.A
        comptime assert name.byte_length() > 0, "field names must be nonempty"
        comptime assert not Self.Fields.contains_static[
            name
        ](), "duplicate static record field"
        comptime F = RecordField[
            C,
            G,
            Self.Fields,
            Missing,
            Omit,
            False,
            _optional_missing[C.A, Missing],
            _optional_omit[C.A, Omit],
            name,
        ]
        return RecordBuilder[Self.T, F](
            F(
                RecordName.literal(name),
                codec^,
                getter^,
                missing^,
                omit^,
                Optional(pure_default^),
                self.fields^,
            )
        )

    def optional_named[
        C: ReusablePureCodec & HasSchemaAst,
        G: RecordGetter,
        Missing: def() -> C.A,
        Omit: def(C.A) -> Bool,
    ](
        deinit self,
        var name: RecordName,
        var getter: G,
        var codec: C,
        var missing: Missing,
        var omit: Omit,
        var pure_default: Optional[JsonValue] = None,
    ) -> RecordBuilder[
        Self.T,
        RecordField[
            C,
            G,
            Self.Fields,
            Missing,
            Omit,
            False,
            _optional_missing[C.A, Missing],
            _optional_omit[C.A, Omit],
        ],
    ]:
        comptime assert (
            G.Record == Self.T
        ), "field getter must borrow this record type"
        comptime assert (
            G.Field == C.A
        ), "field getter must borrow the exact decoded field type"
        comptime F = RecordField[
            C,
            G,
            Self.Fields,
            Missing,
            Omit,
            False,
            _optional_missing[C.A, Missing],
            _optional_omit[C.A, Omit],
        ]
        return RecordBuilder[Self.T, F](
            F(
                name^,
                codec^,
                getter^,
                missing^,
                omit^,
                pure_default^,
                self.fields^,
            )
        )

    def finish[
        K: def(var Self.Fields.Values) -> Self.Fields.Record
    ](
        deinit self,
        policy: ParsePolicy,
        var resources: RecordResources,
        var construct: K,
    ) raises SchemaIssue -> RecordCodec[Self.Fields, K]:
        comptime assert (
            Self.Fields.Record == Self.T
        ), "record constructor must consume this field list"
        resources.policy = policy
        var properties: PreparedValues[SchemaProperty]
        try:
            properties = PreparedValues[SchemaProperty](
                resources.controls, self.fields.count()
            )
        except error:
            raise SchemaIssue.backing(error)
        self.fields.properties(properties, resources)
        var ast = SchemaAst.new(
            SchemaShape.object(properties^, policy.unknown_fields),
            resources.controls,
        )
        ast.prepare(policy.limits, resources.controls)
        try:
            var fields = (
                resources.controls.reserve[Self.Fields]()
                .initialize(self.fields^)
                .share()
            )
            var constructor = (
                resources.controls.reserve[K]().initialize(construct^).share()
            )
            return RecordCodec[Self.Fields, K](
                fields^, constructor^, resources^, ast^, policy
            )
        except error:
            raise SchemaIssue.backing(error)


comptime PreparedRecordBuilder = RecordBuilder
