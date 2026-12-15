"""Physical, bounded representation and issue traversal admission."""
from std.sys import size_of
from .issue import SchemaIssue, SchemaIssueKind, SchemaResource
from .json import JsonValue
from .context import ParseContext, ParsePolicy, ParseLimits
from .writer import PreparedJsonWriterPool
from .writer_state import JsonWriterPolicy
from .owned_writer import JsonWriter
from .validation import (
    check_prepared_json,
    check_json_limits,
    check_json_policy,
)
from ..cache.index import _row_bytes, _prepare_rows, CacheList
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    MemoryError,
    SlotPool,
    PreparedMemory,
    _checked_add,
)
from ..memory.buffer import PreparedValues


@fieldwise_init
struct PreparedJsonValidationDemand(ImplicitlyCopyable):
    var region_bytes: Int
    var startup_arc_controls: Int
    var startup_arc_payload_bytes: Int


@fieldwise_init
struct PreparedJsonValidationCapacity(ImplicitlyCopyable):
    var checks: Int
    var depth: Int

    def storage_bytes(self) raises MemoryError -> Int:
        if self.checks < 0 or self.depth < 0:
            raise MemoryError(MemoryError.InvalidRange)
        return _checked_add(
            PreparedMemory.storage_bytes(0, 0, CACHE_LINE_ALIGNMENT),
            _row_bytes[Int](self.checks, self.depth),
        )

    def demand(self) raises MemoryError -> PreparedJsonValidationDemand:
        return PreparedJsonValidationDemand(self.storage_bytes(), 0, 0)


@fieldwise_init
struct IssueScan(Movable):
    var count: Int
    var resource: Bool
    var physical: Optional[SchemaIssue]


def physical_cause(issue: SchemaIssue) -> Optional[SchemaIssue]:
    if issue.kind == SchemaIssueKind.memory_refused:
        if issue.memory:
            return SchemaIssue.backing(issue.memory.value())
        return SchemaIssue(SchemaIssueKind.memory_refused)
    var limit = (
        issue.kind == SchemaIssueKind.limit_exceeded
        or issue.kind == SchemaIssueKind.byte_limit
        or issue.kind == SchemaIssueKind.depth_limit
        or issue.kind == SchemaIssueKind.node_limit
        or issue.kind == SchemaIssueKind.collection_limit
        or issue.kind == SchemaIssueKind.issue_limit
    )
    if (
        issue.kind == SchemaIssueKind.context_paths_limit
        or issue.kind == SchemaIssueKind.writer_boundaries_limit
        or (
            limit
            and (
                issue.resource == SchemaResource.JsonDocuments
                or issue.resource == SchemaResource.WriterBoundaries
                or issue.resource == SchemaResource.ContextPaths
                or issue.resource == SchemaResource.RepresentationChecks
                or issue.resource == SchemaResource.IssueTraversals
            )
        )
    ):
        var result = SchemaIssue(
            issue.kind, issue.offset, issue.expected, issue.actual
        )
        result.resource = issue.resource
        result._unsigned_resource_demand = issue._unsigned_resource_demand
        return result^
    return None


def _resource(issue: SchemaIssue) -> Bool:
    return (
        issue.kind == SchemaIssueKind.memory_refused
        or issue.kind == SchemaIssueKind.resource_demand
        or issue.kind == SchemaIssueKind.pattern_limit
        or issue.kind == SchemaIssueKind.byte_limit
        or issue.kind == SchemaIssueKind.depth_limit
        or issue.kind == SchemaIssueKind.node_limit
        or issue.kind == SchemaIssueKind.collection_limit
        or issue.kind == SchemaIssueKind.issue_limit
        or issue.kind == SchemaIssueKind.context_paths_limit
        or issue.kind == SchemaIssueKind.writer_boundaries_limit
        or issue.kind == SchemaIssueKind.limit_exceeded
    )


struct _ValidationRows:
    pass


@fieldwise_init
struct PreparedJsonLimitsReservation(Movable):
    var _scratch: CacheList[Int]
    var _writer: JsonWriter
    var _limits: ParseLimits

    def check(deinit self, value: JsonValue) raises SchemaIssue:
        from .context import SchemaErrorMode, UnknownFields, DuplicateFields

        var policy = ParsePolicy(
            self._limits,
            SchemaErrorMode.first(),
            UnknownFields.ignore(),
            DuplicateFields.keep_last(),
        )
        check_json_limits(value, policy)
        ref document = value._unsafe_owner.value().value()
        var current = value._index
        while True:
            var node = document.read(current)
            if node.first >= 0:
                try:
                    self._scratch.append(current)
                except error:
                    raise SchemaIssue.backing(error)
                current = node.first
                continue
            while current != value._index:
                node = document.read(current)
                if node.next >= 0:
                    current = node.next
                    break
                current = node.parent
                _ = self._scratch.remove(len(self._scratch) - 1)
            else:
                self._writer.tree(value)
                if not self._writer._complete():
                    raise SchemaIssue(SchemaIssueKind.invalid_definition)
                return


@fieldwise_init
struct PreparedJsonValidationPool(Movable):
    var _scratch: SlotPool[PreparedValues[Int]]
    var _writers: PreparedJsonWriterPool

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedJsonValidationCapacity,
        writers: PreparedJsonWriterPool,
    ) raises MemoryError -> Self:
        _ = capacity.storage_bytes()
        var rows = _prepare_rows[Int, _ValidationRows](
            plan, capacity.checks, capacity.depth
        )
        return Self(rows^, writers.try_clone())

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._scratch.try_clone(), self._writers.try_clone())

    def scan_issue(self, root: SchemaIssue) raises SchemaIssue -> IssueScan:
        var path: CacheList[Int]
        try:
            path = CacheList[Int].checkout(self._scratch)
        except error:
            var issue = SchemaIssue(SchemaIssueKind.resource_demand)
            issue.resource = SchemaResource.IssueTraversals
            raise issue^
        return _scan_issue_path(root, path, True)

    def count_issue(self, issue: SchemaIssue) raises SchemaIssue -> Int:
        return self.scan_issue(issue).count

    def reserve_parse_limits(
        self, limits: ParseLimits
    ) raises MemoryError -> PreparedJsonLimitsReservation:
        var scratch = CacheList[Int].checkout(self._scratch)
        var writer = self._writers.admit_counting(
            JsonWriterPolicy(limits.bytes, limits.depth)
        )
        return PreparedJsonLimitsReservation(scratch^, writer^, limits)

    def check_parse_limits(
        self, value: JsonValue, policy: ParsePolicy
    ) raises SchemaIssue:
        var admitted: PreparedJsonLimitsReservation
        try:
            admitted = self.reserve_parse_limits(policy.limits)
        except error:
            raise SchemaIssue.backing(error)
        admitted^.check(value)

    def check(
        self, value: JsonValue, mut context: ParseContext
    ) raises SchemaIssue:
        var scratch: CacheList[Int]
        var writer: JsonWriter
        var depth = context.policy.limits.depth
        if context._schema_policy:
            depth = context._schema_policy.value().json_depth
        try:
            scratch = CacheList[Int].checkout(self._scratch)
            writer = self._writers.admit_counting(
                JsonWriterPolicy(context.policy.limits.bytes, depth)
            )
        except error:
            raise SchemaIssue.limit(SchemaResource.RepresentationChecks)
        check_json_policy(value, context, scratch.remaining())
        writer.tree(value)
        if not writer._complete():
            raise SchemaIssue(SchemaIssueKind.invalid_definition)


def _scan_issue_path(
    root: SchemaIssue,
    mut path: CacheList[Int],
    prepared: Bool,
    stop_on_resource: Bool = False,
) raises SchemaIssue -> IssueScan:
    var result = IssueScan(0, False, None)
    var current = Pointer[SchemaIssue, origin_of(root)](to=root)
    while True:
        if result.count < Int.max:
            result.count += 1
        result.resource = result.resource or _resource(current[])
        if not result.physical:
            result.physical = physical_cause(current[])
        if stop_on_resource and result.resource:
            return result^
        if len(current[].children()):
            try:
                path.append(0)
            except error:
                if prepared:
                    raise SchemaIssue(SchemaIssueKind.issue_limit)
                raise SchemaIssue.backing(error)
        while True:
            if not len(path):
                return result^
            current = Pointer(to=root)
            for ancestor in range(len(path) - 1):
                var children = current[].children()
                current = children.unsafe_ptr().unsafe_offset(
                    path.get(ancestor) - 1
                )
            var next = path.get(len(path) - 1)
            var children = current[].children()
            if next < len(children):
                _ = path.remove(len(path) - 1)
                path.push_reserved(next + 1)
                current = children.unsafe_ptr().unsafe_offset(next)
                break
            _ = path.remove(len(path) - 1)


def scan_issue_owned(
    root: SchemaIssue, memory: PreparedMemory, stop_on_resource: Bool = False
) raises SchemaIssue -> IssueScan:
    var path: CacheList[Int]
    try:
        path = CacheList[Int](memory)
    except error:
        raise SchemaIssue.backing(error)
    return _scan_issue_path(root, path, False, stop_on_resource)
