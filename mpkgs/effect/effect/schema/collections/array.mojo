"""Ordinary R-backed and fixed managed homogeneous JSON array codecs."""
from ..codec import (
    ReusablePureCodec,
    ValidatingCodec,
    WritingCodec,
    JsonWritingCodec,
    RawPureCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec,
)
from ..owned_writer import JsonWriter
from ..ast import HasSchemaAst, SchemaAst, SchemaShape
from ..json import JsonValue, PreparedJsonParserPool, ValueKind
from ..context import ParseContext, ParsePolicy
from ..issue import SchemaIssue, SchemaIssueKind, SchemaResource, IssueSegment
from ..prepared_array import PreparedJsonArray, PreparedJsonArrayPool
from ..validation import check_prepared_json, check_json_limits
from ..document import PreparedJsonDocument, admit_document, growing_document
from ..writer import emit
from ...encoding.bytes import PreparedBytes
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues
from std.builtin.rebind import rebind_var, rebind
from ._context import child_at, retain_context, unbounded_policy, json_policy


def at_index(
    var issue: SchemaIssue,
    index: Int,
    memory: PreparedMemory,
    context: Optional[ParseContext] = None,
) -> SchemaIssue:
    if context:
        try:
            var selected = context.value().issue_memory()
            if selected:
                selected.value().at(issue, IssueSegment.index(index))
                return issue^
        except error:
            return SchemaIssue.backing(error)
    try:
        issue.prepend_owned(IssueSegment.index(index), memory)
    except error:
        return SchemaIssue.backing(error)
    return issue^


def at_index(
    var issue: SchemaIssue,
    index: Int,
    memory: PreparedMemory,
    context: ParseContext,
) -> SchemaIssue:
    try:
        var selected = context.issue_memory()
        if selected:
            selected.value().at(issue, IssueSegment.index(index))
            return issue^
    except error:
        return SchemaIssue.backing(error)
    return at_index(issue^, index, memory)


def check_count(
    count: Int, maximum: Optional[Int], context: ParseContext
) raises SchemaIssue:
    var bound = context.policy.limits.collection
    if maximum:
        bound = min(bound, maximum.value())
    if count > bound:
        raise SchemaIssue.limit(SchemaResource.Width)


trait ArrayTarget(Deinitable, Movable):
    comptime prepared: Bool
    comptime Item: Movable & Deinitable
    comptime A: Movable & Deinitable

    def try_clone(self) raises MemoryError -> Self:
        ...

    def reserve(
        self, count: Int, memory: PreparedMemory
    ) raises MemoryError -> Self.A:
        ...

    def append(self, mut value: Self.A, var item: Self.Item) raises MemoryError:
        ...

    def items(
        self, ref value: Self.A
    ) -> Span[mut=False, Self.Item, origin_of(value)]:
        ...


@fieldwise_init
struct OrdinaryArrayTarget[T: Movable & Deinitable](ArrayTarget):
    comptime prepared = False
    comptime Item = Self.T
    comptime A = PreparedValues[Self.T]

    def try_clone(self) raises MemoryError -> Self:
        return Self()

    def reserve(
        self, count: Int, memory: PreparedMemory
    ) raises MemoryError -> Self.A:
        return Self.A(memory, count)

    def append(self, mut value: Self.A, var item: Self.T) raises MemoryError:
        value.append(item^)

    def items(
        self, ref value: Self.A
    ) -> Span[mut=False, Self.T, origin_of(value)]:
        var items = value.as_span()
        return Span(
            unsafe_ptr=Pointer[Self.T, origin_of(value)](
                unsafe_from_address=Int(items.unsafe_ptr())
            ),
            length=len(items),
        )


@fieldwise_init
struct ManagedArrayTarget[T: Movable & Deinitable](ArrayTarget):
    comptime prepared = True
    comptime Item = Self.T
    comptime A = PreparedJsonArray[Self.T]
    var arrays: PreparedJsonArrayPool[Self.T]

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.arrays.try_clone())

    def reserve(
        self, count: Int, memory: PreparedMemory
    ) raises MemoryError -> Self.A:
        var result = self.arrays.reserve()
        if count > result.capacity():
            raise MemoryError(MemoryError.NoSlot, count, result.capacity())
        return result^

    def append(self, mut value: Self.A, var item: Self.T) raises MemoryError:
        value.append(item^)

    def items(
        self, ref value: Self.A
    ) -> Span[mut=False, Self.T, origin_of(value)]:
        var items = value.as_slice()
        return Span(
            unsafe_ptr=Pointer[Self.T, origin_of(value)](
                unsafe_from_address=Int(items.unsafe_ptr())
            ),
            length=len(items),
        )


struct JsonArrayCodec[
    C: ReusablePureCodec & HasSchemaAst,
    Target: ArrayTarget = OrdinaryArrayTarget[C.A],
](
    HasSchemaAst,
    JsonWritingCodec where conforms_to(C, JsonWritingCodec),
    RawPureCodec,
    UnconfiguredCodec,
    UnconfiguredValidatingCodec where conforms_to(C, ValidatingCodec),
    WritingCodec where conforms_to(C, WritingCodec),
):
    comptime A = Self.Target.A
    comptime Encoded = JsonValue
    var element: Self.C
    var target: Self.Target
    var output: Optional[PreparedJsonParserPool]
    var memory: PreparedMemory
    var maximum: Optional[Int]
    var policy: ParsePolicy
    var _ast: SchemaAst

    @staticmethod
    def check_roles():
        comptime assert (
            Self.C.Encoded == JsonValue
        ), "JSON element codec encoded type must be JsonValue"
        comptime assert (
            Self.Target.Item == Self.C.A
        ), "array target item must equal child A"

    def __init__(
        out self,
        var element: Self.C,
        var target: Self.Target,
        output: PreparedJsonParserPool,
        memory: PreparedMemory,
        maximum: Optional[Int] = None,
        policy: Optional[ParsePolicy] = None,
    ) raises SchemaIssue:
        var selected: Optional[PreparedJsonParserPool] = None
        comptime if Self.Target.prepared:
            try:
                selected = output.try_clone()
            except error:
                raise SchemaIssue.backing(error)
        self = Self._new(element^, target^, selected^, memory, maximum, policy)

    def __init__(
        out self,
        var element: Self.C,
        var target: Self.Target,
        memory: PreparedMemory,
        maximum: Optional[Int] = None,
        policy: Optional[ParsePolicy] = None,
    ) raises SchemaIssue:
        comptime assert (
            not Self.Target.prepared
        ), "managed JSON arrays require selected output pool"
        self = Self._new(element^, target^, None, memory, maximum, policy)

    @staticmethod
    def _new(
        var element: Self.C,
        var target: Self.Target,
        var output: Optional[PreparedJsonParserPool],
        memory: PreparedMemory,
        maximum: Optional[Int],
        policy: Optional[ParsePolicy],
    ) raises SchemaIssue -> Self:
        Self.check_roles()
        if maximum and maximum.value() <= 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        var child_ast: SchemaAst
        var selected: PreparedMemory
        try:
            child_ast = element.ast().try_clone()
            selected = memory.try_clone()
        except error:
            raise SchemaIssue.backing(error)
        var shape = SchemaShape.sequence(child_ast^, maximum, memory)
        var ast = SchemaAst.new(shape^, memory)
        var fallback = policy.value() if policy else unbounded_policy()
        return Self(
            element=element^,
            target=target^,
            output=output^,
            memory=selected^,
            maximum=maximum,
            policy=fallback,
            ast=ast^,
        )

    def __init__(
        out self,
        *,
        var element: Self.C,
        var target: Self.Target,
        var output: Optional[PreparedJsonParserPool],
        var memory: PreparedMemory,
        maximum: Optional[Int],
        policy: ParsePolicy,
        var ast: SchemaAst,
    ):
        Self.check_roles()
        self.element = element^
        self.target = target^
        self.output = output^
        self.memory = memory^
        self.maximum = maximum
        self.policy = policy
        self._ast = ast^

    def try_clone(self) raises MemoryError -> Self:
        var output: Optional[PreparedJsonParserPool] = None
        if self.output:
            output = self.output.value().try_clone()
        return Self(
            element=self.element.try_clone(),
            target=self.target.try_clone(),
            output=output^,
            memory=self.memory.try_clone(),
            maximum=self.maximum,
            policy=self.policy,
            ast=self._ast.try_clone(),
        )

    def ast(ref self) -> ref[self] SchemaAst:
        return self._ast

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
        return self._decode(value, context)

    def _decode(
        self, value: JsonValue, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> Self.A:
        var policy = json_policy(context, self.policy)
        var kind = value.kind()
        if kind != ValueKind.array:
            raise SchemaIssue(
                SchemaIssueKind.type_mismatch, 0, ValueKind.array, kind
            )
        var count = value.count()
        var bound = policy.limits.collection
        if self.maximum:
            bound = min(bound, self.maximum.value())
        if count > bound:
            raise SchemaIssue.limit(SchemaResource.Width)
        var result: Self.A
        try:
            result = self.target.reserve(count, self.memory)
        except error:
            raise SchemaIssue.backing(error)
        var cursor = value.view().first_child()
        for index in range(count):
            var selected = child_at(context, index)
            var decoded: Self.C.A
            try:
                if not cursor:
                    raise SchemaIssue(
                        SchemaIssueKind.collection_limit, 0, count, index
                    )
                var item = cursor.value()
                cursor = item.next_sibling()
                var child = value._materialize(item)
                decoded = self.element.decode_in_ref(
                    rebind_var[Self.C.Encoded](child^), selected
                )
            except issue:
                raise at_index(issue^, index, self.memory, context)
            try:
                self.target.append(
                    result, rebind_var[Self.Target.Item](decoded^)
                )
            except error:
                raise SchemaIssue.backing(error)
        return result^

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
        return self._encode(value, context)

    def _encode(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue -> JsonValue:
        var policy = json_policy(context, self.policy)
        var items = self.target.items(value)
        var bound = policy.limits.collection
        if self.maximum:
            bound = min(bound, self.maximum.value())
        if len(items) > bound:
            raise SchemaIssue.limit(SchemaResource.Width)
        comptime if Self.Target.prepared:
            var document = admit_document(self.output.value(), policy)
            var root = document.make(
                ValueKind.array, 1, StaticString("").as_bytes()
            )
            document.preflight_array(root, len(items))
            for index in range(len(items)):
                document.preflight_array(root, 1)
                var selected = child_at(context, index)
                var encoded: Self.C.Encoded
                try:
                    encoded = self.element.encode_in_ref(
                        rebind[Self.C.A](items[index]), selected
                    )
                except issue:
                    raise at_index(issue^, index, self.memory, context)
                var child = document.copy_value(
                    rebind_var[JsonValue](encoded^), 2
                )
                document.append(root, child, StaticString("").as_bytes())
            return document^.finish(root)
        else:
            var encoded_items: PreparedValues[JsonValue]
            try:
                encoded_items = PreparedValues[JsonValue](
                    self.memory, len(items)
                )
            except error:
                raise SchemaIssue.backing(error)
            for index in range(len(items)):
                var selected = child_at(context, index)
                var encoded: Self.C.Encoded
                try:
                    encoded = self.element.encode_in_ref(
                        rebind[Self.C.A](items[index]), selected
                    )
                except issue:
                    raise at_index(issue^, index, self.memory, context)
                try:
                    encoded_items.append(rebind_var[JsonValue](encoded^))
                except error:
                    raise SchemaIssue.backing(error)
            var document = growing_document(self.memory)
            var root = document.make(
                ValueKind.array, 1, StaticString("").as_bytes()
            )
            var encoded = encoded_items.as_span()
            for index in range(len(encoded)):
                var child = document.copy_value(encoded[index], 2)
                document.append(root, child, StaticString("").as_bytes())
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
        var policy = json_policy(context, self.policy)
        var items = self.target.items(value)
        var bound = policy.limits.collection
        if self.maximum:
            bound = min(bound, self.maximum.value())
        if len(items) > bound:
            raise SchemaIssue.limit(SchemaResource.Width)
        for index in range(len(items)):
            var selected = child_at(context, index)
            try:
                self.element.validate_in_ref(
                    rebind[Self.C.A](items[index]), selected
                )
            except issue:
                raise at_index(issue^, index, self.memory, context)

    def write(
        self,
        value: Self.A,
        mut output: PreparedBytes,
        mut context: ParseContext,
    ) raises SchemaIssue where conforms_to(Self.C, WritingCodec):
        context.visit()
        var items = self.target.items(value)
        check_count(len(items), self.maximum, context)
        var start = len(output)
        try:
            emit(output, UInt8(91))
            for index in range(len(items)):
                if index:
                    emit(output, UInt8(44))
                try:
                    var child_context = context.child(IssueSegment.index(index))
                    self.element.write(
                        rebind[Self.C.A](items[index]), output, child_context
                    )
                except issue:
                    raise at_index(issue^, index, self.memory, context)
            emit(output, UInt8(93))
            if len(output) - start > context.policy.limits.bytes:
                raise SchemaIssue(
                    SchemaIssueKind.byte_limit,
                    0,
                    context.policy.limits.bytes,
                    len(output) - start,
                )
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
        var items = self.target.items(value)
        if self.maximum and len(items) > self.maximum.value():
            raise SchemaIssue.limit(SchemaResource.Width)
        writer.begin_array()
        for index in range(len(items)):
            try:
                self.element.write_json_ref(
                    rebind[Self.C.A](items[index]), writer
                )
            except issue:
                raise writer.issue_at(issue^, IssueSegment.index(index))
        writer.end_array()


def json_array[
    C: ReusablePureCodec & HasSchemaAst
](
    var element: C,
    output: PreparedJsonParserPool,
    memory: PreparedMemory,
    maximum: Optional[Int] = None,
    policy: Optional[ParsePolicy] = None,
) raises SchemaIssue -> JsonArrayCodec[C]:
    return JsonArrayCodec[C](
        element^, OrdinaryArrayTarget[C.A](), output, memory, maximum, policy
    )


def json_prepared_array[
    C: ReusablePureCodec & HasSchemaAst
](
    var element: C,
    var arrays: PreparedJsonArrayPool[C.A],
    output: PreparedJsonParserPool,
    memory: PreparedMemory,
    maximum: Optional[Int] = None,
    policy: Optional[ParsePolicy] = None,
) raises SchemaIssue -> JsonArrayCodec[C, ManagedArrayTarget[C.A]]:
    return JsonArrayCodec[C, ManagedArrayTarget[C.A]](
        element^,
        ManagedArrayTarget[C.A](arrays^),
        output,
        memory,
        maximum,
        policy,
    )


# Ordinary construction needs only the selected R-owned backing authority.
def json_array[
    C: ReusablePureCodec & HasSchemaAst
](
    var element: C, memory: PreparedMemory, maximum: Optional[Int] = None
) raises SchemaIssue -> JsonArrayCodec[C]:
    return JsonArrayCodec[C](
        element^, OrdinaryArrayTarget[C.A](), memory, maximum
    )
