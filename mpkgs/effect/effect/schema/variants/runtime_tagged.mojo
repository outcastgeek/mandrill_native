"""Runtime-length tagged definitions using owned typed codec and matcher records."""
from .tagged import (
    VariantProjection,
    EnumBranches,
    TypedTaggedEnumBuilder,
    TaggedEnumCodec,
    variant_ast,
    variant_issue,
    _clone,
    _part,
    _text,
    _prefix,
)
from ..ast import HasSchemaAst, SchemaAst, SchemaProperty
from ..ast_text import SchemaText
from ..codec import RawPureCodec, ReusablePureCodec, UnconfiguredCodec
from ..codec_parts.boxed import BoxedPureCodec
from ..json import JsonValue, PreparedJsonParserPool, _equal
from ..context import ParseContext, ParsePolicy
from ..validation_pool import PreparedJsonValidationPool
from ..issue import SchemaIssue, SchemaIssueKind
from ..owned_writer import JsonWriter
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    PreparedMemory,
    SharedSlot,
    SharedErasedLease,
    MemoryError,
    _checked_add,
)
from ...memory.buffer import PreparedValues
from std.builtin.rebind import rebind_var


@fieldwise_init
struct _Payload[
    T: Movable & Deinitable,
    C: ReusablePureCodec & HasSchemaAst,
    P: VariantProjection,
    K: def(var C.A) -> T,
](HasSchemaAst, RawPureCodec, UnconfiguredCodec):
    comptime A = Self.T
    comptime Encoded = JsonValue
    var codec: Self.C
    var projection: SharedSlot[Self.P]
    var construct: SharedSlot[Self.K]

    def _view[
        origin: ImmOrigin
    ](self, value: Pointer[Self.T, origin]) -> Optional[
        Pointer[Self.C.A, origin]
    ]:
        comptime assert (
            Self.P.Container == Self.T and Self.P.Payload == Self.C.A
        ), "variant projection must borrow exact payload"
        var projected = self.projection.value().get(
            value.unsafe_bitcast[Self.P.Container]()
        )
        if projected:
            return projected.value().unsafe_bitcast[Self.C.A]()
        return None

    def ast(ref self) -> ref[self] SchemaAst:
        return Pointer[SchemaAst, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.codec.ast()))
        )[]

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.codec.try_clone(),
            self.projection.try_clone(),
            self.construct.try_clone(),
        )

    def decode_callback_ref(
        self, value: Self.Encoded, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        return self.decode_in_ref(value, context)

    def encode_callback_ref(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.Encoded:
        return self.encode_in_ref(value, context)

    def decode_in_ref(
        self, input: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.T:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "variant payload must encode JSON"
        return self.construct.value()(
            self.codec.decode_in_ref(
                Pointer(to=input).unsafe_bitcast[Self.C.Encoded]()[], context
            )
        )

    def encode_in_ref(
        self, value: Self.T, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "variant payload must encode JSON"
        var projected = self._view(Pointer(to=value))
        if not projected:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var output = self.codec.encode_in_ref(projected.value()[], context)
        return rebind_var[JsonValue](output^)

    def decode(
        self, input: JsonValue, mut context: ParseContext
    ) raises SchemaIssue -> Self.T:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "variant payload must encode JSON"
        return self.construct.value()(
            self.codec.decode(
                Pointer(to=input).unsafe_bitcast[Self.C.Encoded]()[], context
            )
        )

    def encode(
        self, value: Self.T, mut context: ParseContext
    ) raises SchemaIssue -> JsonValue:
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "variant payload must encode JSON"
        var projected = self._view(Pointer(to=value))
        if not projected:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var output = self.codec.encode(projected.value()[], context)
        return rebind_var[JsonValue](output^)

    def decode_unconfigured(
        self, input: JsonValue
    ) raises SchemaIssue -> Self.T:
        var context: Optional[ParseContext] = None
        return self.decode_in_ref(input, context)

    def encode_unconfigured(
        self, value: Self.T
    ) raises SchemaIssue -> JsonValue:
        var context: Optional[ParseContext] = None
        return self.encode_in_ref(value, context)

    def has_type_validator(self) -> Bool:
        return self.codec.has_type_validator()

    def has_writer(self) -> Bool:
        return self.codec.has_writer()

    def validate_callback_ref(
        self, value: Self.T, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self.validate_in_ref(value, context)

    def validate_in_ref(
        self, value: Self.T, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        var projected = self._view(Pointer(to=value))
        if not projected:
            raise SchemaIssue(SchemaIssueKind.invalid_tag)
        self.codec.validate_in_ref(projected.value()[], context)

    def write_json_ref(
        self, value: Self.T, mut writer: JsonWriter
    ) raises SchemaIssue:
        var projected = self._view(Pointer(to=value))
        if not projected:
            raise SchemaIssue(SchemaIssueKind.invalid_tag)
        self.codec.write_json_ref(projected.value()[], writer)

    def write_raw_ref(
        self, value: Self.T, mut writer: JsonWriter
    ) raises SchemaIssue:
        var projected = self._view(Pointer(to=value))
        if not projected:
            raise SchemaIssue(SchemaIssueKind.invalid_tag)
        self.codec.write_raw_ref(projected.value()[], writer)


@fieldwise_init
struct _Variant[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var tag: SchemaText
    var codec: BoxedPureCodec[Self.T, JsonValue]
    var matcher: SharedErasedLease
    var matches: def(Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.T) thin -> Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        # The matcher thunk and erased owner are paired from P below. The
        # application value remains an ordinary typed borrow of exactly T.

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.tag.try_clone(),
            self.codec.try_clone(),
            self.matcher.try_clone(),
            self.matches,
        )


def _matches[
    T: Movable & Deinitable, P: VariantProjection
](pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin], value: T) -> Bool:
    comptime assert P.Container == T, "matcher must borrow exact container"
    return Bool(
        pointer.unsafe_bitcast[P]()[].get(
            Pointer(to=value).unsafe_bitcast[P.Container]()
        )
    )


@fieldwise_init
struct RuntimeVariants[T: Movable & Deinitable](EnumBranches):
    comptime Container = Self.T
    comptime supports_validation = False
    comptime supports_writing = False
    comptime supports_unconfigured = True
    comptime supports_unconfigured_validation = False
    var rows: SharedSlot[PreparedValues[_Variant[Self.T]]]

    def count(self) -> Int:
        return len(self.rows.value())

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.rows.try_clone())

    def _row(
        self, index: Int
    ) raises SchemaIssue -> Pointer[_Variant[Self.T], origin_of(self)]:
        if index < 0 or index >= self.count():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var values = self.rows.value().as_span()
        return Pointer[_Variant[Self.T], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=values[index]))
        )

    def has_tag(self, tag: Span[mut=False, UInt8, _]) -> Bool:
        var values = self.rows.value().as_span()
        for index in range(len(values)):
            if _equal(values[index].tag.as_span(), tag):
                return True
        return False

    def matching(self, value: Self.T) -> Tuple[Int, Int]:
        var count = 0
        var selected = -1
        var rows = self.rows.value().as_span()
        for index in range(len(rows)):
            if rows[index].matches(rows[index].matcher._unsafe_data(), value):
                count += 1
                selected = index
        return count, selected

    def matches(self, value: Self.T) -> Int:
        var count, _ = self.matching(value)
        return count

    def has_validator(self) -> Bool:
        var rows = self.rows.value().as_span()
        for index in range(len(rows)):
            if not rows[index].codec.has_type_validator():
                return False
        return True

    def has_writer(self) -> Bool:
        var rows = self.rows.value().as_span()
        for index in range(len(rows)):
            if not rows[index].codec.has_writer():
                return False
        return True

    def _tag_index(
        self, tag: Span[mut=False, UInt8, _]
    ) raises SchemaIssue -> Int:
        var values = self.rows.value().as_span()
        for index in range(len(values)):
            if _equal(values[index].tag.as_span(), tag):
                return index
        raise SchemaIssue(SchemaIssueKind.invalid_tag)

    def decode(
        self,
        tag: Span[mut=False, UInt8, _],
        payload: JsonValue,
        mut context: ParseContext,
        content: SchemaText,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self.T:
        var row = self._row(self._tag_index(tag))
        var child = context.child(_part(0, content))
        var selected = Optional(child^)
        try:
            return row[].codec.decode_callback_ref(payload, selected)
        except issue:
            raise _prefix(issue^, content, row[].tag, memory)

    def decode_unconfigured(
        self,
        tag: Span[mut=False, UInt8, _],
        payload: JsonValue,
        content: SchemaText,
        memory: PreparedMemory,
    ) raises SchemaIssue -> Self.T:
        var row = self._row(self._tag_index(tag))
        var selected: Optional[ParseContext] = None
        try:
            return row[].codec.decode_callback_ref(payload, selected)
        except issue:
            raise _prefix(issue^, content, row[].tag, memory)

    def encode(
        self,
        value: Self.T,
        mut context: ParseContext,
        content: SchemaText,
        memory: PreparedMemory,
        selected: Int,
    ) raises SchemaIssue -> Tuple[SchemaText, JsonValue]:
        var row = self._row(selected)
        var child = context.child(_part(0, content))
        var selected_context = Optional(child^)
        try:
            return _clone(row[].tag), row[].codec.encode_callback_ref(
                value, selected_context
            )
        except issue:
            raise _prefix(issue^, content, row[].tag, memory)

    def encode_unconfigured(
        self,
        value: Self.T,
        content: SchemaText,
        memory: PreparedMemory,
        selected: Int,
    ) raises SchemaIssue -> Tuple[SchemaText, JsonValue]:
        var row = self._row(selected)
        var context: Optional[ParseContext] = None
        try:
            return _clone(row[].tag), row[].codec.encode_callback_ref(
                value, context
            )
        except issue:
            raise _prefix(issue^, content, row[].tag, memory)

    def validate(
        self,
        value: Self.T,
        mut context: ParseContext,
        memory: PreparedMemory,
        selected: Int,
    ) raises SchemaIssue:
        var row = self._row(selected)
        var child = context.descend()
        try:
            var selected_context = Optional(child^)
            row[].codec.validate_callback_ref(value, selected_context)
        except issue:
            raise variant_issue(issue^, row[].tag, memory)

    def validate_unconfigured(
        self, value: Self.T, memory: PreparedMemory, selected: Int
    ) raises SchemaIssue:
        var row = self._row(selected)
        var context: Optional[ParseContext] = None
        try:
            row[].codec.validate_callback_ref(value, context)
        except issue:
            raise variant_issue(issue^, row[].tag, memory)

    def write(
        self,
        value: Self.T,
        mut writer: JsonWriter,
        tag_field: SchemaText,
        content: SchemaText,
        selected: Int,
    ) raises SchemaIssue:
        var row = self._row(selected)
        writer.begin_object()
        writer.property(_text(tag_field))
        writer.string(_text(row[].tag))
        writer.property(_text(content))
        row[].codec.write_json_ref(value, writer)
        writer.end_object()

    def ast_children(
        self,
        mut children: PreparedValues[SchemaProperty],
        tag_field: SchemaText,
        content: SchemaText,
        policy: ParsePolicy,
        memory: PreparedMemory,
    ) raises SchemaIssue:
        var rows = self.rows.value().as_span()
        for index in range(len(rows)):
            var schema = variant_ast(
                rows[index].tag,
                rows[index].codec.ast(),
                tag_field,
                content,
                policy,
                memory,
            )
            try:
                children.append(SchemaProperty.child(schema^))
            except error:
                raise SchemaIssue.backing(error)


@fieldwise_init
struct TaggedEnumBuilder[T: Movable & Deinitable](Movable):
    var tag_field: SchemaText
    var content_field: SchemaText
    var memory: PreparedMemory
    var parser: Optional[PreparedJsonParserPool]
    var validation: Optional[PreparedJsonValidationPool]
    var rows: PreparedValues[_Variant[Self.T]]

    @staticmethod
    def new(
        var tag: SchemaText,
        var content: SchemaText,
        memory: PreparedMemory,
        parser: PreparedJsonParserPool,
        validation: Optional[PreparedJsonValidationPool] = None,
    ) raises MemoryError -> Self:
        var selected: Optional[PreparedJsonValidationPool] = None
        if validation:
            selected = validation.value().try_clone()
        return Self(
            tag^,
            content^,
            memory.try_clone(),
            parser.try_clone(),
            selected^,
            PreparedValues[_Variant[Self.T]](memory, 0),
        )

    @staticmethod
    def new(
        var tag: SchemaText, var content: SchemaText, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(
            tag^,
            content^,
            memory.try_clone(),
            None,
            None,
            PreparedValues[_Variant[Self.T]](memory, 0),
        )

    def variant[
        C: ReusablePureCodec & HasSchemaAst,
        P: VariantProjection,
        K: def(var C.A) -> Self.T,
    ](
        deinit self,
        var tag: SchemaText,
        var codec: C,
        var project: P,
        var construct: K,
    ) raises SchemaIssue -> Self:
        comptime assert (
            C.Encoded == JsonValue
            and P.Container == Self.T
            and P.Payload == C.A
        ), "variant roles must agree exactly"
        require_owned_capture[C]()
        require_owned_capture[P]()
        require_owned_capture[K]()
        if len(tag) == 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        for index in range(len(self.rows)):
            if _equal(self.rows.as_span()[index].tag.as_span(), tag.as_span()):
                raise SchemaIssue(SchemaIssueKind.invalid_definition)
        try:
            var required = _checked_add(len(self.rows), 1)
            var cap = self.rows.capacity()
            if required > cap:
                var grown = required
                if cap <= Int.max // 2:
                    grown = max(required, cap * 2)
                try:
                    self.rows.reserve_capacity(self.memory, grown)
                except error:
                    if grown > required:
                        self.rows.reserve_capacity(self.memory, required)
                    else:
                        raise error^
            var projection = (
                self.memory.reserve[P]().initialize(project^).share()
            )
            var constructor = (
                self.memory.reserve[K]().initialize(construct^).share()
            )
            var matcher = projection.try_clone().erase()
            var payload = _Payload[Self.T, C, P, K](
                codec^, projection^, constructor^
            )
            var boxed = BoxedPureCodec[Self.T, JsonValue].from_codec(
                payload^, self.memory
            )
            self.rows.append(
                _Variant[Self.T](tag^, boxed^, matcher^, _matches[Self.T, P])
            )
        except error:
            raise SchemaIssue.backing(error)
        return self^

    def finish(
        deinit self, policy: ParsePolicy
    ) raises SchemaIssue -> TaggedEnumCodec[RuntimeVariants[Self.T]]:
        var rows: SharedSlot[PreparedValues[_Variant[Self.T]]]
        try:
            rows = (
                self.memory.reserve[PreparedValues[_Variant[Self.T]]]()
                .initialize(self.rows^)
                .share()
            )
        except error:
            raise SchemaIssue.backing(error)
        var builder = TypedTaggedEnumBuilder[RuntimeVariants[Self.T]](
            RuntimeVariants[Self.T](rows^),
            self.tag_field^,
            self.content_field^,
            self.memory^,
            self.parser^,
            self.validation^,
        )
        return builder^.finish(policy)


@fieldwise_init
struct PreparedTaggedEnumBuilder[T: Movable & Deinitable](Movable):
    var _builder: TaggedEnumBuilder[Self.T]

    @staticmethod
    def new(
        var tag: SchemaText,
        var content: SchemaText,
        memory: PreparedMemory,
        output: PreparedJsonParserPool,
        validation: PreparedJsonValidationPool,
    ) raises MemoryError -> Self:
        return Self(
            TaggedEnumBuilder[Self.T].new(
                tag^, content^, memory, output, Optional(validation.try_clone())
            )
        )

    def variant[
        C: ReusablePureCodec & HasSchemaAst,
        P: VariantProjection,
        K: def(var C.A) -> Self.T,
    ](
        deinit self,
        var tag: SchemaText,
        var codec: C,
        var project: P,
        var construct: K,
    ) raises SchemaIssue -> Self:
        return Self(self._builder^.variant(tag^, codec^, project^, construct^))

    def finish(
        deinit self, policy: ParsePolicy
    ) raises SchemaIssue -> TaggedEnumCodec[RuntimeVariants[Self.T]]:
        return self._builder^.finish(policy)
