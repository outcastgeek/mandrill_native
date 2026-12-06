"""Actual selected text, path and issue records used by binary diagnostics."""
from .issue import (
    SchemaIssue,
    SchemaIssueKind,
    IssueSegment,
    _IssueBacking,
    _IssueOwner,
)
from .prepared_array import PreparedJsonArrayPool
from ..encoding.bytes import PreparedBytePool
from ..memory.storage import PreparedMemory, Region, SlotPool, MemoryError
from std.sys import size_of, align_of
from ..memory.buffer import PreparedValues


struct PreparedIssueMemory(Movable):
    var paths: PreparedJsonArrayPool[IssueSegment]
    var text: Optional[PreparedBytePool]
    var _records: SlotPool[_IssueBacking]
    var _text_frames: PreparedMemory
    var _children: Optional[PreparedJsonArrayPool[SchemaIssue]]
    var _matches: Optional[SlotPool[PreparedValues[Int]]]
    var _diagnostic_text: Optional[PreparedJsonArrayPool[UInt8]]

    def __init__[
        Tag: AnyType
    ](
        out self,
        var paths: PreparedJsonArrayPool[IssueSegment],
        var text: PreparedBytePool,
        var records: Region[Tag],
        text_frames: PreparedMemory,
    ) raises MemoryError:
        def initialize(index: Int) raises MemoryError -> _IssueBacking:
            return _IssueBacking()

        self.paths = paths^
        self.text = text^
        self._records = records^.prepare_pool[_IssueBacking](initialize)
        self._text_frames = text_frames.try_clone()
        self._children = None
        self._matches = None
        self._diagnostic_text = None

    def __init__(
        out self,
        *,
        var paths: PreparedJsonArrayPool[IssueSegment],
        var text: Optional[PreparedBytePool],
        var records: SlotPool[_IssueBacking],
        var text_frames: PreparedMemory,
        var children: Optional[PreparedJsonArrayPool[SchemaIssue]] = None,
        var matches: Optional[SlotPool[PreparedValues[Int]]] = None,
        var diagnostic_text: Optional[PreparedJsonArrayPool[UInt8]] = None,
    ):
        self.paths = paths^
        self.text = text^
        self._records = records^
        self._text_frames = text_frames^
        self._children = children^
        self._matches = matches^
        self._diagnostic_text = diagnostic_text^

    @staticmethod
    def record_bytes() -> Int:
        return size_of[_IssueBacking]()

    @staticmethod
    def record_alignment() -> Int:
        return align_of[_IssueBacking]()

    def try_clone(self) raises MemoryError -> Self:
        var text: Optional[PreparedBytePool] = None
        var children: Optional[PreparedJsonArrayPool[SchemaIssue]] = None
        var matches: Optional[SlotPool[PreparedValues[Int]]] = None
        var diagnostic_text: Optional[PreparedJsonArrayPool[UInt8]] = None
        if self.text:
            text = self.text.value().try_clone()
        if self._children:
            children = self._children.value().try_clone()
        if self._matches:
            matches = self._matches.value().try_clone()
        if self._diagnostic_text:
            diagnostic_text = self._diagnostic_text.value().try_clone()
        return Self(
            paths=self.paths.try_clone(),
            text=text^,
            records=self._records.try_clone(),
            text_frames=self._text_frames.try_clone(),
            children=children^,
            matches=matches^,
            diagnostic_text=diagnostic_text^,
        )

    def field(
        self, name: Span[mut=False, UInt8, _]
    ) raises MemoryError -> IssueSegment:
        if self._diagnostic_text:
            var builder = self.reserve_text()
            builder.write_bytes(name)
            try:
                return IssueSegment.diagnostic_text(
                    0, builder^.finish().into_bytes()
                )
            except:
                raise MemoryError(MemoryError.InvalidLayout)
        var text = self.text.value().checkout()
        text.extend(name)
        var frozen = text^.share(self._text_frames)
        # Callers pass names already validated by schema/JSON ownership. The
        # constructor checks again; no text mutation remains in the safe API.
        try:
            return IssueSegment.prepared_field(frozen^)
        except issue:
            raise MemoryError(MemoryError.InvalidLayout)

    def at(
        self, mut issue: SchemaIssue, var segment: IssueSegment
    ) raises MemoryError:
        var prefix = Optional(segment^)
        var replacement = self.copy_issue(issue, prefix)
        issue = replacement^

    def copy_issue(
        self, source: SchemaIssue, prefix: Optional[IssueSegment] = None
    ) raises MemoryError -> SchemaIssue:
        var result = SchemaIssue(
            source.kind, source.offset, source.expected, source.actual
        )
        result.resource = source.resource
        result._unsigned_resource_demand = source._unsigned_resource_demand
        result.version_expected = source.version_expected
        result.version_actual = source.version_actual
        if source.memory:
            result.memory = source.memory.value().copy()
        var paths = source.path_segments()
        var children = source.children()
        var matches = source.matches()
        var owner: Optional[_IssueOwner] = None
        if prefix or len(paths) or len(children) or len(matches):
            owner = _IssueOwner(self._records.try_checkout())
        if source.detail:
            result.detail = source.detail.value().try_clone()
        if source.operand:
            result.operand = source.operand.value().try_clone()
        if len(source.path()):
            if self._diagnostic_text:
                var path = self._diagnostic_text.value().reserve_shared()
                for byte in source.path():
                    path.append(byte)
                result._encoded_path = path^.publish()
            elif self.text:
                var path = self.text.value().checkout()
                path.extend(source.path())
                result._path = path^
            else:
                raise MemoryError(MemoryError.UnsupportedRunContract)
        if prefix or len(paths):
            var path = self.paths.reserve_shared()
            if len(paths) > path.capacity() - Int(Bool(prefix)):
                raise MemoryError(MemoryError.NoSlot)
            if prefix:
                path.append(prefix.value().try_clone())
            for index in range(len(paths)):
                path.append(paths[index].try_clone())
            owner.value()._unsafe_lease.value().path = path^.publish()
        if len(children):
            var copied = self.children(len(children))
            for index in range(len(children)):
                copied.append(self.copy_issue(children[index], prefix))
            owner.value()._unsafe_lease.value().children = copied^.publish()
        if len(matches):
            if not self._matches:
                raise MemoryError(MemoryError.UnsupportedRunContract)
            var values = self._matches.value().try_checkout()
            if len(matches) > values.value().capacity():
                raise MemoryError(MemoryError.NoSlot)
            for index in matches:
                values.value().append(index)
            owner.value()._unsafe_lease.value().matches = _MatchLease(values^)
        result._record = owner^
        return result^

    def unknown(
        self, name: Span[mut=False, UInt8, _]
    ) raises MemoryError -> SchemaIssue:
        var issue = SchemaIssue(SchemaIssueKind.unknown_field)
        issue.detail = self.field(name)
        return issue^

    def syntax(self, offset: Int) -> SchemaIssue:
        var builder: PreparedDiagnosticTextBuilder
        try:
            builder = self.reserve_text()
        except error:
            return SchemaIssue.backing(error)
        var bytes: SharedPreparedJsonArray[UInt8]
        try:
            builder.write_text("invalid JSON at byte ")
            builder.write_format(offset)
            bytes = builder^.finish().into_bytes()
        except error:
            var memory = error.memory_error()
            if memory:
                return SchemaIssue.backing(memory.value())
            return SchemaIssue(SchemaIssueKind.invalid_definition)
        var issue = SchemaIssue(SchemaIssueKind.invalid_json, offset)
        try:
            issue.detail = IssueSegment.diagnostic_text(5, bytes^)
        except error:
            return error^
        return issue^

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedIssueMemoryCapacity,
        path_frames: PreparedMemory,
        child_frames: PreparedMemory,
        text_frames: PreparedMemory,
    ) raises MemoryError -> Self:
        _ = capacity.demand()
        var paths = _prepare_rows[IssueSegment, _IssuePaths](
            plan, capacity.paths.arrays, capacity.paths.elements
        )
        var children = _prepare_rows[SchemaIssue, _IssueChildren](
            plan, capacity.children.arrays, capacity.children.elements
        )
        var text = _prepare_rows[UInt8, _IssueTexts](
            plan, capacity.text.arrays, capacity.text.elements
        )
        var matches = _prepare_rows[Int, _IssueMatches](
            plan, capacity.match_lists, capacity.matches_per_list
        )
        var records = plan.partition(
            Partition[_IssueRecords](capacity.records, size_of[_IssueBacking]())
        )

        def initialize(index: Int) raises MemoryError -> _IssueBacking:
            return _IssueBacking()

        return Self(
            paths=PreparedJsonArrayPool[IssueSegment](
                vectors=paths^,
                frames=path_frames.try_clone(),
                elements=capacity.paths.elements,
            ),
            text=None,
            records=records^.prepare_pool[_IssueBacking](initialize),
            text_frames=text_frames.try_clone(),
            children=PreparedJsonArrayPool[SchemaIssue](
                vectors=children^,
                frames=child_frames.try_clone(),
                elements=capacity.children.elements,
            ),
            matches=matches^,
            diagnostic_text=PreparedJsonArrayPool[UInt8](
                vectors=text^,
                frames=text_frames.try_clone(),
                elements=capacity.text.elements,
            ),
        )

    def child_pool(
        self,
    ) raises MemoryError -> ref[self] PreparedJsonArrayPool[SchemaIssue]:
        if not self._children:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        ref pool = self._children.value()
        return Pointer[PreparedJsonArrayPool[SchemaIssue], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=pool))
        )[]

    def children(
        self, minimum: Int = 0
    ) raises MemoryError -> PreparedJsonArrayBuilder[SchemaIssue]:
        var builder = self.child_pool().reserve_shared()
        if minimum < 0 or minimum > builder.capacity():
            raise MemoryError(MemoryError.NoSlot)
        return builder^

    def reserve_text(self) raises MemoryError -> PreparedDiagnosticTextBuilder:
        if not self._diagnostic_text:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        return PreparedDiagnosticTextBuilder(
            self._diagnostic_text.value().reserve_shared(), None
        )

    def reserve_match_indices(
        self, minimum: Int
    ) raises MemoryError -> PreparedMatchIndices:
        var owner = self._records.try_checkout()
        if not self._matches:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        var values = self._matches.value().try_checkout()
        if minimum < 0 or minimum > values.value().capacity():
            raise MemoryError(MemoryError.NoSlot)
        return PreparedMatchIndices(_MatchLease(values^), _IssueOwner(owner^))


from .prepared_array import (
    PreparedJsonArrayCapacity,
    PreparedJsonArrayDemand,
    PreparedJsonArrayBuilder,
    SharedPreparedJsonArray,
)
from .issue import _MatchLease
from .issue_text import PreparedDiagnosticTextBuilder
from ..memory.storage import MemoryPlan, Partition, _checked_add, _checked_mul
from ..cache.index import _prepare_rows, _row_bytes


struct _IssuePaths:
    pass


struct _IssueChildren:
    pass


struct _IssueTexts:
    pass


struct _IssueMatches:
    pass


struct _IssueRecords:
    pass


@fieldwise_init
struct PreparedIssueMemoryDemand(ImplicitlyCopyable):
    var paths: PreparedJsonArrayDemand
    var children: PreparedJsonArrayDemand
    var text: PreparedJsonArrayDemand
    var region_bytes: Int
    var requested_match_bytes: Int


@fieldwise_init
struct PreparedIssueMemoryCapacity(ImplicitlyCopyable):
    var paths: PreparedJsonArrayCapacity
    var children: PreparedJsonArrayCapacity
    var text: PreparedJsonArrayCapacity
    var match_lists: Int
    var matches_per_list: Int
    var records: Int

    def demand(self) raises MemoryError -> PreparedIssueMemoryDemand:
        var paths = self.paths.demand[IssueSegment]()
        var children = self.children.demand[SchemaIssue]()
        var text = self.text.demand[UInt8]()
        paths.region_bytes = _row_bytes[IssueSegment](
            self.paths.arrays, self.paths.elements
        )
        children.region_bytes = _row_bytes[SchemaIssue](
            self.children.arrays, self.children.elements
        )
        text.region_bytes = _row_bytes[UInt8](
            self.text.arrays, self.text.elements
        )
        var total = _checked_add(
            _checked_add(paths.region_bytes, children.region_bytes),
            text.region_bytes,
        )
        total = _checked_add(
            total, _row_bytes[Int](self.match_lists, self.matches_per_list)
        )
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                self.records, size_of[_IssueBacking]()
            ),
        )
        return PreparedIssueMemoryDemand(
            paths,
            children,
            text,
            total,
            _checked_mul(
                _checked_mul(self.match_lists, self.matches_per_list),
                size_of[Int](),
            ),
        )


@fieldwise_init
struct PreparedMatchIndices(Movable):
    var _values: _MatchLease
    var _owner: _IssueOwner

    def as_slice(self) -> Span[mut=False, Int, origin_of(self)]:
        var values = self._values._unsafe_lease.value().as_span()
        return Span(
            unsafe_ptr=Pointer[Int, origin_of(self)](
                unsafe_from_address=Int(values.unsafe_ptr())
            ),
            length=len(values),
        )

    def push(mut self, index: Int) raises MemoryError:
        self._values._unsafe_lease.value().append(index)

    def into_issue(deinit self) -> SchemaIssue:
        var issue = SchemaIssue(SchemaIssueKind.ambiguous_alternatives)
        self._owner._unsafe_lease.value().matches = self._values^
        issue._record = self._owner^
        return issue^


def selected_issue_at_control(
    memory: Optional[PreparedIssueMemory],
    var issue: SchemaIssue,
    var segment: IssueSegment,
) -> Tuple[SchemaIssue, Bool]:
    from .validation_pool import physical_cause

    try:
        if not memory:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        memory.value().at(issue, segment^)
        return issue^, False
    except error:
        if physical_cause(issue):
            return issue^, True
        return SchemaIssue.backing(error), True


def selected_issue_at(
    memory: Optional[PreparedIssueMemory],
    var issue: SchemaIssue,
    var segment: IssueSegment,
) -> SchemaIssue:
    var result, refused = selected_issue_at_control(memory, issue^, segment^)
    return result^


from ..core.outcome import Outcome


__extension SchemaIssue:
    def try_clone_prepared(
        self, memory: PreparedIssueMemory
    ) raises MemoryError -> Self:
        return memory.copy_issue(self)

    def try_at_prepared(
        deinit self, var segment: IssueSegment, memory: PreparedIssueMemory
    ) -> Outcome[Self, Tuple[MemoryError, Self]]:
        var prefix = Optional(segment^)
        try:
            return Outcome[Self, Tuple[MemoryError, Self]].success(
                memory.copy_issue(self, prefix)
            )
        except error:
            return Outcome[Self, Tuple[MemoryError, Self]].failure(
                (error^, self^)
            )
