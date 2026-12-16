"""Typed schema diagnostics with prepared, origin-checked path ownership."""
from ..encoding.bytes import PreparedBytes, SharedPreparedBytes
from std.collections.string import StringSpan
from ..memory.storage import MemoryError
from ..memory.storage import PreparedMemory, SharedSlot, PoolLease
from ..memory.buffer import PreparedValues
from ..encoding.owned import EncodingBytes
from .prepared_array import SharedPreparedJsonArray, PreparedJsonArrayPool
from .ast_text import SchemaText
from ..core.capture import UnsafeAuditedCapture, require_owned_capture


struct SchemaIssueKind:
    comptime invalid_json = 1
    comptime type_mismatch = 2
    comptime byte_limit = 3
    comptime depth_limit = 4
    comptime node_limit = 5
    comptime collection_limit = 6
    comptime issue_limit = 7
    comptime duplicate_field = 8
    comptime unknown_field = 9
    comptime missing_field = 10
    comptime invalid_number = 11
    comptime invalid_utf8 = 12
    comptime invalid_definition = 13
    comptime missing_validator = 14
    comptime missing_writer = 15
    comptime refinement = 16
    comptime memory_refused = 17
    comptime integer_range = 18
    comptime string_length = 19
    comptime pattern = 20
    comptime literal = 21
    comptime invalid_decimal = 22
    comptime integer_digits_limit = 23
    comptime pattern_limit = 24
    comptime non_finite = 25
    comptime length_mismatch = 26
    comptime context_paths_limit = 27
    comptime multiple = 28
    comptime input_consumed = 29
    comptime no_alternative = 30
    comptime ambiguous_alternatives = 31
    comptime invalid_tag = 32
    comptime version_mismatch = 33
    comptime invalid_value = 34
    comptime json_encoding = 35
    comptime unsupported_representation = 36
    comptime constraint = 37
    comptime resource_demand = 38
    comptime merge_conflict = 39
    comptime writer_boundaries_limit = 40
    comptime limit_exceeded = 41
    comptime pattern_budget = Self.pattern_limit
    comptime out_of_range = Self.integer_range


struct SchemaResource:
    comptime Bytes = 1
    comptime Depth = 2
    comptime Width = 3
    comptime JsonDocuments = 4
    comptime IssueTraversals = 5
    comptime RepresentationChecks = 6
    comptime ContextPaths = 7
    comptime WriterBoundaries = 8
    comptime Steps = 9
    comptime Issues = 10
    comptime JsonDepth = 11
    comptime IntegerDigits = 12
    comptime StringLength = 13
    comptime PatternSteps = 14


struct IssueSegment(Movable):
    """Exact path role; text is immutable prepared UTF-8 or a static literal."""

    var kind: Int
    var position: Int
    var _text: Optional[SharedPreparedBytes]
    var _static: StaticString
    var _ordinary: Optional[SharedSlot[EncodingBytes]]
    var _diagnostic: Optional[SharedPreparedJsonArray[UInt8]]

    def __init__(
        out self,
        *,
        kind: Int,
        position: Int = 0,
        var text: Optional[SharedPreparedBytes] = None,
        literal: StaticString = "",
    ):
        self.kind = kind
        self.position = position
        self._text = text^
        self._static = literal
        self._ordinary = None
        self._diagnostic = None

    @staticmethod
    def owned_field(
        name: Span[mut=False, UInt8, _], memory: PreparedMemory
    ) raises MemoryError -> Self:
        try:
            _ = StringSpan(from_utf8=name)
        except:
            raise MemoryError(MemoryError.InvalidLayout)
        var text = EncodingBytes(memory)
        text.extend(name)
        var segment = Self(kind=0)
        segment._ordinary = (
            memory.reserve[EncodingBytes]().initialize(text^).share()
        )
        return segment^

    @staticmethod
    def schema_text(kind: Int, name: SchemaText) raises MemoryError -> Self:
        """Retain the same immutable metadata owner without copying its bytes.
        """
        try:
            _ = StringSpan(from_utf8=name.as_span())
        except:
            raise MemoryError(MemoryError.InvalidLayout)
        if name._owner.isa[SharedPreparedBytes]():
            return Self(
                kind=kind, text=name._owner[SharedPreparedBytes].try_clone()
            )
        var segment = Self(kind=kind)
        segment._ordinary = name._owner[SharedSlot[EncodingBytes]].try_clone()
        return segment^

    @staticmethod
    def from_schema_text(kind: Int, var name: SchemaText) -> Self:
        """Transfer validated schema metadata without another retain."""
        var owner = name^.into_owner()
        if owner.isa[SharedPreparedBytes]():
            return Self(kind=kind, text=owner^.unwrap[SharedPreparedBytes]())
        var segment = Self(kind=kind)
        segment._ordinary = owner^.unwrap[SharedSlot[EncodingBytes]]()
        return segment^

    @staticmethod
    def index(position: Int) -> Self:
        return Self(kind=1, position=position)

    @staticmethod
    def alternative(position: Int) -> Self:
        return Self(kind=4, position=position)

    @staticmethod
    def field(name: StaticString) -> Self:
        return Self(kind=0, literal=name)

    @staticmethod
    def variant(name: StaticString) -> Self:
        return Self(kind=2, literal=name)

    @staticmethod
    def property_name(name: StaticString) -> Self:
        return Self(kind=3, literal=name)

    @staticmethod
    def prepared_field(
        var name: SharedPreparedBytes,
    ) raises SchemaIssue -> Self:
        return Self.prepared_text(0, name^)

    @staticmethod
    def prepared_property_name(
        var name: SharedPreparedBytes,
    ) raises SchemaIssue -> Self:
        return Self.prepared_text(3, name^)

    @staticmethod
    def prepared_text(
        kind: Int, var name: SharedPreparedBytes
    ) raises SchemaIssue -> Self:
        try:
            _ = StringSpan(from_utf8=name.as_span())
        except error:
            raise SchemaIssue(SchemaIssueKind.invalid_utf8, error.valid_up_to())
        return Self(kind=kind, text=name^)

    @staticmethod
    def diagnostic_text(
        kind: Int, var name: SharedPreparedJsonArray[UInt8]
    ) raises SchemaIssue -> Self:
        try:
            _ = StringSpan(from_utf8=name.as_slice())
        except error:
            raise SchemaIssue(SchemaIssueKind.invalid_utf8, error.valid_up_to())
        var result = Self(kind=kind)
        result._diagnostic = name^
        return result^

    def try_clone(self) raises MemoryError -> Self:
        var text: Optional[SharedPreparedBytes] = None
        if self._text:
            text = self._text.value().try_clone()
        var segment = Self(
            kind=self.kind,
            position=self.position,
            text=text^,
            literal=self._static,
        )
        if self._ordinary:
            segment._ordinary = self._ordinary.value().try_clone()
        if self._diagnostic:
            segment._diagnostic = self._diagnostic.value().try_clone()
        return segment^

    def clone_owned(self, memory: PreparedMemory) raises MemoryError -> Self:
        if self._text or self._diagnostic:
            var result = Self.owned_field(self.text().as_bytes(), memory)
            result.kind = self.kind
            return result^
        return self.try_clone()

    def text(self) -> StringSpan[origin_of(self)]:
        if self._diagnostic:
            var bytes = self._diagnostic.value().as_slice()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        if self._ordinary:
            var bytes = self._ordinary.value().value().as_slice()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        if self._text:
            var bytes = self._text.value().as_span()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        var bytes = self._static.as_bytes()
        return StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        )


@fieldwise_init
struct _MatchLease(Movable):
    var _unsafe_lease: PoolLease[PreparedValues[Int]]

    def __deinit__(deinit self):
        while len(self._unsafe_lease.value()):
            _ = self._unsafe_lease.value().pop()
        _ = self._unsafe_lease^


struct _IssueBacking(Movable):
    var path: Optional[SharedPreparedJsonArray[IssueSegment]]
    var children: Optional[SharedPreparedJsonArray[SchemaIssue]]
    var matches: Optional[_MatchLease]

    def __init__(out self):
        self.path = None
        self.children = None
        self.matches = None

    def clear(mut self):
        self.path = None
        self.children = None
        self.matches = None


@fieldwise_init
struct _IssueOwner(Movable):
    var _unsafe_lease: PoolLease[_IssueBacking]

    def __deinit__(deinit self):
        # Nested owners retire outside the record pool's gate. Keep this exact
        # exclusive record alive until clearing its complete payload finishes.
        self._unsafe_lease.value().clear()
        _ = self._unsafe_lease^


struct SchemaIssue(Movable, UnsafeAuditedCapture, Writable):
    """Bounded facts and an optional retained prepared JSON-pointer path.

    No native String or collection is allocated to represent an issue. A failed
    physical reservation retains its original MemoryError in memory.
    """

    var kind: Int
    var offset: Int
    var expected: Int
    var actual: Int
    var memory: Optional[MemoryError]
    var _path: Optional[PreparedBytes]
    var _encoded_path: Optional[SharedPreparedJsonArray[UInt8]]
    var _ordinary_encoded_path: Optional[SharedSlot[EncodingBytes]]
    var _ordinary_path: Optional[PreparedValues[IssueSegment]]
    var _prepared_path: Optional[SharedPreparedJsonArray[IssueSegment]]
    var detail: Optional[IssueSegment]
    var _record: Optional[_IssueOwner]
    var _ordinary_children: Optional[PreparedValues[SchemaIssue]]
    var _prepared_children: Optional[SharedPreparedJsonArray[SchemaIssue]]
    var _ordinary_matches: Optional[PreparedValues[Int]]
    var operand: Optional[IssueSegment]
    var resource: Int
    var _unsigned_resource_demand: Optional[Tuple[UInt, UInt]]
    var version_expected: UInt64
    var version_actual: Optional[UInt64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Children/record edges contain only this closed issue family. Text
        # owners are checked independently; no arbitrary payload is erased.
        require_owned_capture[IssueSegment]()

    def __init__(
        out self, kind: Int, offset: Int = 0, expected: Int = 0, actual: Int = 0
    ):
        self.kind = kind
        self.offset = offset
        self.expected = expected
        self.actual = actual
        self.memory = None
        self._path = None
        self._encoded_path = None
        self._ordinary_encoded_path = None
        self._ordinary_path = None
        self._prepared_path = None
        self.detail = None
        self._record = None
        self._ordinary_children = None
        self._prepared_children = None
        self._ordinary_matches = None
        self.operand = None
        self.resource = 0
        self._unsigned_resource_demand = None
        self.version_expected = 0
        self.version_actual = None

    def path_segments(self) -> Span[mut=False, IssueSegment, origin_of(self)]:
        var values: Span[mut=False, IssueSegment, origin_of(self)] = Span[
            mut=False, IssueSegment, origin_of(self)
        ]()
        if self._record and self._record.value()._unsafe_lease.value().path:
            var source = (
                self._record.value()
                ._unsafe_lease.value()
                .path.value()
                .as_slice()
            )
            return Span(
                unsafe_ptr=Pointer[IssueSegment, origin_of(self)](
                    unsafe_from_address=Int(source.unsafe_ptr())
                ),
                length=len(source),
            )
        if self._ordinary_path:
            var source = self._ordinary_path.value().as_span()
            return Span(
                unsafe_ptr=Pointer[IssueSegment, origin_of(self)](
                    unsafe_from_address=Int(source.unsafe_ptr())
                ),
                length=len(source),
            )
        if self._prepared_path:
            var source = self._prepared_path.value().as_slice()
            return Span(
                unsafe_ptr=Pointer[IssueSegment, origin_of(self)](
                    unsafe_from_address=Int(source.unsafe_ptr())
                ),
                length=len(source),
            )
        return values

    def children(self) -> Span[mut=False, SchemaIssue, origin_of(self)]:
        if self._record and self._record.value()._unsafe_lease.value().children:
            var source = (
                self._record.value()
                ._unsafe_lease.value()
                .children.value()
                .as_slice()
            )
            return Span(
                unsafe_ptr=Pointer[SchemaIssue, origin_of(self)](
                    unsafe_from_address=Int(source.unsafe_ptr())
                ),
                length=len(source),
            )
        if self._ordinary_children:
            var source = self._ordinary_children.value().as_span()
            return Span(
                unsafe_ptr=Pointer[SchemaIssue, origin_of(self)](
                    unsafe_from_address=Int(source.unsafe_ptr())
                ),
                length=len(source),
            )
        if self._prepared_children:
            var source = self._prepared_children.value().as_slice()
            return Span(
                unsafe_ptr=Pointer[SchemaIssue, origin_of(self)](
                    unsafe_from_address=Int(source.unsafe_ptr())
                ),
                length=len(source),
            )
        return Span[mut=False, SchemaIssue, origin_of(self)]()

    def matches(self) -> Span[mut=False, Int, origin_of(self)]:
        if self._record and self._record.value()._unsafe_lease.value().matches:
            var source = (
                self._record.value()
                ._unsafe_lease.value()
                .matches.value()
                ._unsafe_lease.value()
                .as_span()
            )
            return Span(
                unsafe_ptr=Pointer[Int, origin_of(self)](
                    unsafe_from_address=Int(source.unsafe_ptr())
                ),
                length=len(source),
            )
        if self._ordinary_matches:
            var source = self._ordinary_matches.value().as_span()
            return Span(
                unsafe_ptr=Pointer[Int, origin_of(self)](
                    unsafe_from_address=Int(source.unsafe_ptr())
                ),
                length=len(source),
            )
        return Span[mut=False, Int, origin_of(self)]()

    def with_children(mut self, var children: PreparedValues[SchemaIssue]):
        if self._record:
            self._record.value()._unsafe_lease.value().children = None
        self._prepared_children = None
        self._ordinary_children = children^

    def with_prepared_children(
        mut self, var children: SharedPreparedJsonArray[SchemaIssue]
    ):
        self._ordinary_children = None
        if self._record:
            self._record.value()._unsafe_lease.value().children = children^
        else:
            self._prepared_children = children^

    def prepend_owned(
        mut self, var segment: IssueSegment, memory: PreparedMemory
    ) raises MemoryError:
        var prefix = Optional(segment^)
        var replacement = self.copy_owned(memory, prefix)
        self = replacement^

    def copy_owned(
        self, memory: PreparedMemory, prefix: Optional[IssueSegment] = None
    ) raises MemoryError -> Self:
        var result = Self(self.kind, self.offset, self.expected, self.actual)
        result.resource = self.resource
        result._unsigned_resource_demand = self._unsigned_resource_demand
        result.version_expected = self.version_expected
        result.version_actual = self.version_actual
        if self.memory:
            result.memory = self.memory.value().copy()
        if self.detail:
            result.detail = self.detail.value().clone_owned(memory)
        if self.operand:
            result.operand = self.operand.value().clone_owned(memory)
        var previous = self.path_segments()
        if prefix or len(previous):
            if prefix and len(previous) == Int.max:
                raise MemoryError(MemoryError.ArithmeticOverflow)
            var path = PreparedValues[IssueSegment](
                memory, len(previous) + Int(Bool(prefix))
            )
            if prefix:
                path.append(prefix.value().clone_owned(memory))
            for index in range(len(previous)):
                path.append(previous[index].clone_owned(memory))
            result._ordinary_path = path^
        if len(self.path()):
            var encoded = EncodingBytes(memory)
            encoded.extend(self.path())
            result._ordinary_encoded_path = (
                memory.reserve[EncodingBytes]().initialize(encoded^).share()
            )
        var children = self.children()
        if len(children):
            var copied = PreparedValues[SchemaIssue](memory, len(children))
            for index in range(len(children)):
                copied.append(children[index].copy_owned(memory, prefix))
            result._ordinary_children = copied^
        var matches = self.matches()
        if len(matches):
            var copied = PreparedValues[Int](memory, len(matches))
            for index in matches:
                copied.append(index)
            result._ordinary_matches = copied^
        return result^

    def prepend_prepared(
        mut self,
        var segment: IssueSegment,
        paths: PreparedJsonArrayPool[IssueSegment],
    ) raises MemoryError:
        var previous = self.path_segments()
        var path = paths.reserve_shared()
        if len(previous) >= path.capacity():
            raise MemoryError(MemoryError.NoSlot)
        path.append(segment^)
        for index in range(len(previous)):
            path.append(previous[index].try_clone())
        if self._record:
            self._record.value()._unsafe_lease.value().path = None
        self._prepared_path = path^.publish()
        self._ordinary_path = None

    @staticmethod
    def backing(error: MemoryError) -> Self:
        var issue = Self(
            SchemaIssueKind.memory_refused, 0, error.available, error.requested
        )
        issue.memory = error.copy()
        return issue^

    @staticmethod
    def demand(resource: Int, maximum: Int, observed: Int) -> Self:
        var issue = Self(SchemaIssueKind.resource_demand, 0, maximum, observed)
        issue.resource = resource
        if maximum >= 0 and observed >= 0:
            issue._unsigned_resource_demand = (UInt(maximum), UInt(observed))
        return issue^

    @staticmethod
    def demand_unsigned(resource: Int, maximum: UInt, observed: UInt) -> Self:
        """Retain exact usize demand; legacy signed projections saturate."""
        var issue = Self(
            SchemaIssueKind.resource_demand,
            0,
            Int(min(maximum, UInt(Int.max))),
            Int(min(observed, UInt(Int.max))),
        )
        issue.resource = resource
        issue._unsigned_resource_demand = (maximum, observed)
        return issue^

    def resource_demand_unsigned(self) -> Optional[Tuple[UInt, UInt]]:
        """Exact (limit, observed) for resource demand, independent of projections.
        """
        return self._unsigned_resource_demand

    @staticmethod
    def limit(resource: Int) -> Self:
        var issue = Self(SchemaIssueKind.limit_exceeded)
        issue.resource = resource
        return issue^

    def with_path(mut self, var path: PreparedBytes):
        self._encoded_path = None
        self._ordinary_encoded_path = None
        self._path = path^

    def diagnostic_text(self) -> Optional[StringSpan[origin_of(self)]]:
        if self.detail and (
            self.kind == SchemaIssueKind.invalid_json
            or self.kind == SchemaIssueKind.json_encoding
            or self.kind == SchemaIssueKind.unknown_field
            or self.kind == SchemaIssueKind.duplicate_field
        ):
            var bytes = self.detail.value().text().as_bytes()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        return None

    def path(self) -> Span[mut=False, UInt8, origin_of(self)]:
        if self._ordinary_encoded_path:
            var bytes = self._ordinary_encoded_path.value().value().as_slice()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        if self._encoded_path:
            var bytes = self._encoded_path.value().as_slice()
            return Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        guard case .some(ref path) = self._path else:
            return Span[mut=False, UInt8, origin_of(self)]()
        var bytes = path.as_span()
        # SAFETY: self retains the path's occupied byte cell across this view.
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(bytes.unsafe_ptr()),
            ),
            length=len(bytes),
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "SchemaIssue(kind=", self.kind, ", offset=", self.offset, ")"
        )
