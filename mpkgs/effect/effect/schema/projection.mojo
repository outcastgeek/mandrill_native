"""Typed wire projection retaining selected nodes and byte-only skipped values."""
from std.utils import Variant
from std.collections.string import StringSpan
from .json import (
    PreparedJsonParserPool,
    JsonValue,
    ValueKind,
    _Parser,
    _Node,
    _Document,
    _validate_utf8,
)
from .document import PreparedJsonDocument, _admit_document
from .context import (
    ParseLimits,
    ParsePolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from .issue import SchemaIssue, SchemaIssueKind
from .issue_memory import PreparedIssueMemory
from ..memory.storage import MemoryError


@fieldwise_init
struct _Record[E: ImplicitlyCopyable & Deinitable](ImplicitlyCopyable):
    var start: Int
    var count: Int
    var expected: Self.E
    var extra: Self.E


@fieldwise_init
struct _Array[E: ImplicitlyCopyable & Deinitable](ImplicitlyCopyable):
    var item: Int
    var expected: Self.E
    var indexed: def(Self.E, Int) thin -> Self.E


@fieldwise_init
struct _String[E: ImplicitlyCopyable & Deinitable](ImplicitlyCopyable):
    var expected: Self.E


@fieldwise_init
struct _Unsigned[E: ImplicitlyCopyable & Deinitable](ImplicitlyCopyable):
    var expected: Self.E
    var accepts: def(StringSpan) thin -> Bool


@fieldwise_init
struct _Unit[E: ImplicitlyCopyable & Deinitable](ImplicitlyCopyable):
    var start: Int
    var count: Int
    var expected: Self.E
    var unknown: Self.E


struct PreparedJsonShape[E: ImplicitlyCopyable & Deinitable](Movable):
    comptime Arm = Variant[
        _Record[Self.E],
        _Array[Self.E],
        _String[Self.E],
        _Unsigned[Self.E],
        _Unit[Self.E],
    ]
    var _arm: Variant[
        _Record[Self.E],
        _Array[Self.E],
        _String[Self.E],
        _Unsigned[Self.E],
        _Unit[Self.E],
    ]

    def __init__(
        out self,
        *,
        var arm: Variant[
            _Record[Self.E],
            _Array[Self.E],
            _String[Self.E],
            _Unsigned[Self.E],
            _Unit[Self.E],
        ],
    ):
        self._arm = arm^

    @staticmethod
    def record(start: Int, count: Int, expected: Self.E, extra: Self.E) -> Self:
        return Self(
            arm=Self.Arm(_Record[Self.E](start, count, expected, extra))
        )

    @staticmethod
    def array(
        item: Int, expected: Self.E, indexed: def(Self.E, Int) thin -> Self.E
    ) -> Self:
        return Self(arm=Self.Arm(_Array[Self.E](item, expected, indexed)))

    @staticmethod
    def string(expected: Self.E) -> Self:
        return Self(arm=Self.Arm(_String[Self.E](expected)))

    @staticmethod
    def unsigned(
        expected: Self.E, accepts: def(StringSpan) thin -> Bool
    ) -> Self:
        return Self(arm=Self.Arm(_Unsigned[Self.E](expected, accepts)))

    @staticmethod
    def unit(start: Int, count: Int, expected: Self.E, unknown: Self.E) -> Self:
        return Self(
            arm=Self.Arm(_Unit[Self.E](start, count, expected, unknown))
        )


@fieldwise_init
struct PreparedJsonField[E: ImplicitlyCopyable & Deinitable](Movable):
    var name: StaticString
    var shape: Int
    var missing: Optional[Self.E]
    var duplicate: Self.E


@fieldwise_init
struct PreparedJsonProjection[
    E: ImplicitlyCopyable & Deinitable,
    shape_origin: ImmOrigin,
    field_origin: ImmOrigin,
    tag_origin: ImmOrigin,
](ImplicitlyCopyable):
    """A finite descriptor graph borrowed as caller-owned arrays; edges are checked indices.
    """

    var shapes: Span[mut=False, PreparedJsonShape[Self.E], Self.shape_origin]
    var fields: Span[mut=False, PreparedJsonField[Self.E], Self.field_origin]
    var tags: Span[mut=False, StaticString, Self.tag_origin]
    var root: Int

    def shape(
        self, index: Int
    ) raises SchemaIssue -> ref[Self.shape_origin] PreparedJsonShape[Self.E]:
        if index < 0 or index >= len(self.shapes):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return self.shapes[index]

    def field(
        self, index: Int
    ) raises SchemaIssue -> ref[Self.field_origin] PreparedJsonField[Self.E]:
        if index < 0 or index >= len(self.fields):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return self.fields[index]

    def tag(self, index: Int) raises SchemaIssue -> StaticString:
        if index < 0 or index >= len(self.tags):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return self.tags[index]


@fieldwise_init
struct _ShapeError[E: ImplicitlyCopyable & Deinitable](Movable):
    var error: Self.E


struct PreparedJsonProjectionError[E: ImplicitlyCopyable & Deinitable](Movable):
    var _arm: Variant[SchemaIssue, _ShapeError[Self.E]]

    def __init__(
        out self, *, var arm: Variant[SchemaIssue, _ShapeError[Self.E]]
    ):
        self._arm = arm^

    @staticmethod
    def json(var issue: SchemaIssue) -> Self:
        return Self(arm=Variant[SchemaIssue, _ShapeError[Self.E]](issue^))

    @staticmethod
    def shape(error: Self.E) -> Self:
        return Self(
            arm=Variant[SchemaIssue, _ShapeError[Self.E]](
                _ShapeError[Self.E](error)
            )
        )

    def is_json(self) -> Bool:
        return self._arm.isa[SchemaIssue]()

    def take_shape(deinit self) -> Self.E:
        return self._arm^.unwrap[_ShapeError[Self.E]]().error

    def take_json(deinit self) -> SchemaIssue:
        return self._arm^.unwrap[SchemaIssue]()


@fieldwise_init
struct _Projection[
    E: ImplicitlyCopyable & Deinitable,
    input_origin: ImmOrigin,
    shape_origin: ImmOrigin,
    field_origin: ImmOrigin,
    tag_origin: ImmOrigin,
](Movable):
    var tokens: _Parser[Self.input_origin]
    var document: PreparedJsonDocument
    var shape_error: Optional[Self.E]
    var description: PreparedJsonProjection[
        Self.E, Self.shape_origin, Self.field_origin, Self.tag_origin
    ]

    def finish(deinit self, root: Int) raises SchemaIssue -> JsonValue:
        _ = self.tokens^
        _ = self.shape_error^
        return self.document^.finish(root)

    def fail(mut self, error: Self.E) raises SchemaIssue -> Int:
        self.shape_error = error
        raise SchemaIssue(SchemaIssueKind.invalid_definition)

    def head(mut self) raises SchemaIssue -> UInt8:
        self.tokens._space()
        if self.tokens._position >= len(self.tokens._input):
            raise self.tokens._syntax()
        return self.tokens._input[self.tokens._position]

    def eat(mut self, byte: UInt8) -> Bool:
        self.tokens._space()
        if (
            self.tokens._position < len(self.tokens._input)
            and self.tokens._input[self.tokens._position] == byte
        ):
            self.tokens._position += 1
            return True
        return False

    def expect(mut self, byte: UInt8) raises SchemaIssue:
        if not self.eat(byte):
            raise self.tokens._syntax()

    def node(
        mut self, kind: Int, depth: Int, start: Int = 0, length: Int = 0
    ) raises SchemaIssue -> Int:
        if depth > self.document._policy.limits.depth:
            raise SchemaIssue(SchemaIssueKind.depth_limit)
        ref document = self.document._document.value()
        if document.used >= self.document._policy.limits.nodes:
            raise SchemaIssue(SchemaIssueKind.node_limit)
        try:
            document.reserve_nodes(document.used + 1)
        except error:
            raise SchemaIssue.backing(error)
        var index = document.used
        document._unsafe_node(index).unsafe_write(
            _Node(kind, -1, -1, -1, -1, 0, start, length, -1, 0, 0, False)
        )
        document.used += 1
        return index

    def check(self, depth: Int) raises SchemaIssue:
        if depth > self.document._policy.limits.depth:
            raise SchemaIssue(SchemaIssueKind.depth_limit)
        if (
            self.document._document.value().used
            >= self.document._policy.limits.nodes
        ):
            raise SchemaIssue(SchemaIssueKind.node_limit)

    def mismatch(
        mut self, head: UInt8, expected: Self.E
    ) raises SchemaIssue -> Int:
        if head != UInt8(123) and head != UInt8(91):
            self.tokens.skip_value()
        return self.fail(expected)

    def value(
        mut self, shape: PreparedJsonShape[Self.E], depth: Int
    ) raises SchemaIssue -> Int:
        var head = self.head()
        if shape._arm.isa[_Record[Self.E]]():
            ref record = shape._arm[_Record[Self.E]]
            if head != UInt8(123) and head != UInt8(91):
                return self.mismatch(head, record.expected)
            return self.record(record, depth, head == UInt8(123))
        if shape._arm.isa[_Array[Self.E]]():
            ref array = shape._arm[_Array[Self.E]]
            if head != UInt8(91):
                return self.mismatch(head, array.expected)
            self.tokens._position += 1
            var parent = self.node(ValueKind.array, depth)
            if not self.eat(UInt8(93)):
                while True:
                    var index = (
                        self.document._document.value().read(parent).count
                    )
                    if index >= self.document._policy.limits.collection:
                        raise SchemaIssue(SchemaIssueKind.collection_limit)
                    var child: Int
                    try:
                        child = self.value(
                            self.description.shape(array.item), depth + 1
                        )
                    except issue:
                        if self.shape_error:
                            self.shape_error = array.indexed(
                                self.shape_error.take(), index
                            )
                        raise issue^
                    self.document.append(parent, child, "".as_bytes())
                    if self.eat(UInt8(93)):
                        break
                    self.expect(UInt8(44))
            return parent
        if shape._arm.isa[_String[Self.E]]():
            if head != UInt8(34):
                return self.mismatch(head, shape._arm[_String[Self.E]].expected)
            self.check(depth)
            var start, length = self.tokens._string()
            return self.node(ValueKind.string, depth, start, length)
        if shape._arm.isa[_Unsigned[Self.E]]():
            ref unsigned = shape._arm[_Unsigned[Self.E]]
            if head != UInt8(45) and (head < UInt8(48) or head > UInt8(57)):
                return self.mismatch(head, unsigned.expected)
            var first = self.tokens._position
            self.tokens._discard = True
            try:
                _ = self.tokens._number()
            except issue:
                self.tokens._discard = False
                raise issue^
            self.tokens._discard = False
            var length = self.tokens._position - first
            var text = Span(
                unsafe_ptr=self.tokens._input.unsafe_ptr().unsafe_offset(first),
                length=length,
            )
            if not unsigned.accepts(StringSpan(unsafe_from_utf8=text)):
                return self.fail(unsigned.expected)
            self.check(depth)
            var start = self.document._document.value().text_len()
            for byte in text:
                self.tokens._write(byte)
            return self.node(ValueKind.number, depth, start, length)
        ref unit = shape._arm[_Unit[Self.E]]
        if head != UInt8(34):
            return self.mismatch(head, unit.expected)
        var position = self.tokens._position
        var matched = False
        for index in range(unit.count):
            var tag = self.description.tag(unit.start + index)
            self.tokens._position = position
            if self.tokens.match_string(tag.as_bytes()):
                matched = True
        self.tokens._position = position
        if not matched:
            self.tokens.skip_value()
            return self.fail(unit.unknown)
        self.check(depth)
        var start, length = self.tokens._string()
        return self.node(ValueKind.string, depth, start, length)

    def record(
        mut self, record: _Record[Self.E], depth: Int, object: Bool
    ) raises SchemaIssue -> Int:
        self.tokens._position += 1
        var parent = self.node(
            ValueKind.object if object else ValueKind.array, depth
        )
        var end = UInt8(125) if object else UInt8(93)
        if not self.eat(end):
            while True:
                var selected = (
                    self.document._document.value().read(parent).count
                )
                if object:
                    self.tokens._space()
                    var position = self.tokens._position
                    self.tokens._discard = True
                    try:
                        _ = self.tokens._string()
                    except issue:
                        self.tokens._discard = False
                        raise issue^
                    self.tokens._discard = False
                    var after = self.tokens._position
                    selected = -1
                    for index in range(record.count):
                        self.tokens._position = position
                        if self.tokens.match_string(
                            self.description.field(
                                record.start + index
                            ).name.as_bytes()
                        ):
                            selected = index
                    self.tokens._position = after
                    self.expect(UInt8(58))
                if selected < 0 or selected >= record.count:
                    self.tokens.skip_value(depth + 1)
                    if not object:
                        return self.fail(record.extra)
                else:
                    ref field = self.description.field(record.start + selected)
                    if object and self.document.find(
                        parent, field.name.as_bytes()
                    ):
                        return self.fail(field.duplicate)
                    if (
                        self.document._document.value().read(parent).count
                        >= self.document._policy.limits.collection
                    ):
                        raise SchemaIssue(SchemaIssueKind.collection_limit)
                    var child = self.value(
                        self.description.shape(field.shape), depth + 1
                    )
                    self.document.append(
                        parent,
                        child,
                        field.name.as_bytes() if object else "".as_bytes(),
                    )
                if self.eat(end):
                    break
                self.expect(UInt8(44))
        for index in range(record.count):
            ref field = self.description.field(record.start + index)
            var present = (
                self.document.find(
                    parent, field.name.as_bytes()
                ) if object else index
                < self.document._document.value().read(parent).count
            )
            if not present and field.missing:
                return self.fail(field.missing.value())
        return parent


__extension PreparedJsonParserPool:
    def read_projected[
        E: ImplicitlyCopyable & Deinitable,
        input_origin: ImmOrigin,
        shape_origin: ImmOrigin,
        field_origin: ImmOrigin,
        tag_origin: ImmOrigin,
    ](
        self,
        input: Span[mut=False, UInt8, input_origin],
        limits: ParseLimits,
        issues: PreparedIssueMemory,
        description: PreparedJsonProjection[
            E, shape_origin, field_origin, tag_origin
        ],
    ) raises PreparedJsonProjectionError[E] -> JsonValue:
        var document: PreparedJsonDocument
        try:
            var policy = ParsePolicy(
                limits,
                SchemaErrorMode.first(),
                UnknownFields.ignore(),
                DuplicateFields.reject(),
            )
            document = _admit_document(self, policy, False)
            if len(input) > limits.bytes:
                raise SchemaIssue(SchemaIssueKind.byte_limit)
        except issue:
            raise PreparedJsonProjectionError[E].json(issue^)
        var tokens = _Parser(
            input,
            Pointer[_Document, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=document._document.value()))
            ),
            document._policy,
        )
        var projection = _Projection[
            E, input_origin, shape_origin, field_origin, tag_origin
        ](tokens^, document^, None, description)
        var root: Int
        try:
            root = projection.value(description.shape(description.root), 1)
            projection.tokens._space()
            if projection.tokens._position != len(input):
                raise projection.tokens._syntax()
        except issue:
            if projection.shape_error:
                raise PreparedJsonProjectionError[E].shape(
                    projection.shape_error.take()
                )
            if (
                issue.kind == SchemaIssueKind.invalid_json
                or issue.kind == SchemaIssueKind.invalid_utf8
            ):
                raise PreparedJsonProjectionError[E].json(
                    issues.syntax(issue.offset)
                )
            raise PreparedJsonProjectionError[E].json(issue^)
        try:
            return projection^.finish(root)
        except issue:
            raise PreparedJsonProjectionError[E].json(issue^)
