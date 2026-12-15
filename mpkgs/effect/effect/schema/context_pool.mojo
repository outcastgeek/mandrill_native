"""Prepared invocation roots and independent immutable parse-path snapshots."""
from std.sys import size_of
from .context import ParseContext, ParsePolicy, SchemaPolicy
from ._context_state import (
    _ContextCounts,
    _ContextPath,
    _ContextStorage,
    IssueSegment,
)
from ..memory.buffer import PreparedValues
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    Region,
    RegionKey,
    MemoryError,
    MemoryPlan,
    Partition,
    _checked_add,
    _checked_mul,
)
from ..encoding.bytes import PreparedBytePool
from .validation_pool import PreparedJsonValidationPool
from .issue_memory import PreparedIssueMemory


@fieldwise_init
struct PreparedParseContextDemand(ImplicitlyCopyable, Writable):
    var region_bytes: Int
    var startup_arc_controls: Int
    var startup_arc_payload_bytes: Int


@fieldwise_init
struct PreparedParseContextCapacity(ImplicitlyCopyable, Writable):
    var roots: Int
    var paths: Int
    var segments_per_path: Int

    def demand(
        self, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> PreparedParseContextDemand:
        if self.roots < 0 or self.paths < 0 or self.segments_per_path < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        var total = _checked_add(
            PreparedMemory.storage_bytes(
                self.roots, size_of[_ContextCounts](), alignment
            ),
            PreparedMemory.storage_bytes(
                self.paths, size_of[_ContextPath](), alignment
            ),
        )
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                self.paths,
                max(
                    1,
                    _checked_mul(
                        self.segments_per_path, size_of[IssueSegment]()
                    ),
                ),
                alignment,
            ),
        )
        return PreparedParseContextDemand(total, 0, 0)


struct PreparedParseContextPool(Movable):
    var _storage: _ContextStorage

    def __init__(out self, *, var storage: _ContextStorage):
        self._storage = storage^

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedParseContextCapacity,
        issues: PreparedBytePool,
    ) raises MemoryError -> Self:
        _ = capacity.demand()
        var roots = plan.partition(
            Partition[_ContextRootRecords](
                capacity.roots, size_of[_ContextCounts]()
            )
        )
        var paths = plan.partition(
            Partition[_ContextPathRecords](
                capacity.paths, size_of[_ContextPath]()
            )
        )
        var bytes = plan.partition(
            Partition[_ContextPathBytes](
                capacity.paths,
                max(
                    1,
                    _checked_mul(
                        capacity.segments_per_path, size_of[IssueSegment]()
                    ),
                ),
            )
        )
        return Self.prepare(roots^, paths^, bytes._memory, issues, capacity)

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedParseContextCapacity,
        frames: PreparedMemory,
    ) raises MemoryError -> Self:
        _ = capacity.demand()
        var roots = plan.partition(
            Partition[_ContextRootRecords](
                capacity.roots, size_of[_ContextCounts]()
            )
        )
        var paths = plan.partition(
            Partition[_ContextPathRecords](
                capacity.paths, size_of[_ContextPath]()
            )
        )
        var bytes = plan.partition(
            Partition[_ContextPathBytes](
                capacity.paths,
                max(
                    1,
                    _checked_mul(
                        capacity.segments_per_path, size_of[IssueSegment]()
                    ),
                ),
            )
        )

        def root(index: Int) raises MemoryError -> _ContextCounts:
            return _ContextCounts()

        def path(
            index: Int,
        ) raises MemoryError {bytes, capacity} -> _ContextPath:
            return _ContextPath(
                PreparedValues[IssueSegment](
                    bytes._memory, capacity.segments_per_path
                )
            )

        return Self(
            storage=_ContextStorage(
                roots^.prepare_pool[_ContextCounts](root),
                paths^.prepare_pool[_ContextPath](path),
                None,
                capacity.segments_per_path,
                None,
                None,
                frames.try_clone(),
            )
        )

    @staticmethod
    def prepare[
        RootTag: AnyType, PathTag: AnyType
    ](
        var roots: Region[RootTag],
        var paths: Region[PathTag],
        backing: PreparedMemory,
        issues: PreparedBytePool,
        capacity: PreparedParseContextCapacity,
    ) raises MemoryError -> Self:
        _ = capacity.demand()
        if (
            roots.select(RegionKey[RootTag]()).usage().capacity
            != capacity.roots
            or paths.select(RegionKey[PathTag]()).usage().capacity
            != capacity.paths
        ):
            raise MemoryError(MemoryError.InvalidLayout)

        def root(index: Int) raises MemoryError -> _ContextCounts:
            return _ContextCounts()

        def path(
            index: Int,
        ) raises MemoryError {backing, capacity} -> _ContextPath:
            return _ContextPath(
                PreparedValues[IssueSegment](
                    backing, capacity.segments_per_path
                )
            )

        var root_pool = roots^.prepare_pool[_ContextCounts](root)
        var path_pool = paths^.prepare_pool[_ContextPath](path)
        return Self(
            storage=_ContextStorage(
                root_pool^,
                path_pool^,
                issues.try_clone(),
                capacity.segments_per_path,
                None,
                None,
                None,
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(storage=self._storage.try_clone())

    def with_json_validation(
        deinit self, var validation: PreparedJsonValidationPool
    ) -> Self:
        self._storage.json_validation = validation^
        return self^

    def with_issue_memory(deinit self, var issues: PreparedBytePool) -> Self:
        self._storage.issues = issues^
        return self^

    def with_issue_memory(deinit self, var issues: PreparedIssueMemory) -> Self:
        self._storage.issue_memory = issues^
        return self^

    def try_context(
        self, policy: SchemaPolicy
    ) raises MemoryError -> ParseContext:
        return ParseContext._prepared(
            policy.parse, policy, self._storage.try_clone()
        )

    def try_context(
        self, policy: ParsePolicy
    ) raises MemoryError -> ParseContext:
        return ParseContext._prepared(policy, None, self._storage.try_clone())

    def try_json_context(
        self, policy: SchemaPolicy
    ) raises MemoryError -> ParseContext:
        if not self._storage.json_validation:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        return self.try_context(policy)


struct _ContextRootRecords:
    pass


struct _ContextPathRecords:
    pass


struct _ContextPathBytes:
    pass
