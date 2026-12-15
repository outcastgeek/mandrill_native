"""Explicit per-invocation parser and traversal policies selected by callers."""
from .issue import SchemaIssue, SchemaIssueKind, SchemaResource
from ..encoding.bytes import PreparedBytePool, PreparedBytes
from ..memory.storage import (
    MemoryError,
    SharedSlot,
    PreparedMemory,
    _Gate,
    _retain,
    _checked_add,
)
from ..memory.buffer import PreparedValues
from ._context_state import (
    _ContextCounts,
    _ContextPathRef,
    _ContextStorage,
    _ContextGate,
    IssueSegment,
)
from .issue_memory import PreparedIssueMemory
from .issue_budget import IssueBudget


@fieldwise_init
struct SchemaErrorMode(ImplicitlyCopyable):
    var accumulate: Bool

    @staticmethod
    def first() -> Self:
        return Self(False)

    @staticmethod
    def all_issues() -> Self:
        return Self(True)


@fieldwise_init
struct UnknownFields(ImplicitlyCopyable):
    var rejects: Bool

    @staticmethod
    def ignore() -> Self:
        return Self(False)

    @staticmethod
    def reject() -> Self:
        return Self(True)


@fieldwise_init
struct DuplicateFields(ImplicitlyCopyable):
    var code: Int

    @staticmethod
    def reject() -> Self:
        return Self(0)

    @staticmethod
    def keep_first() -> Self:
        return Self(1)

    @staticmethod
    def keep_last() -> Self:
        return Self(2)


struct ParseLimits(ImplicitlyCopyable):
    var bytes: Int
    var depth: Int
    var nodes: Int
    var collection: Int
    var issues: Int

    def __init__(
        out self,
        bytes: Int,
        depth: Int,
        nodes: Int,
        collection: Int,
        issues: Int,
    ) raises SchemaIssue:
        if (
            bytes <= 0
            or depth <= 0
            or nodes <= 0
            or collection <= 0
            or issues <= 0
        ):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self.bytes = bytes
        self.depth = depth
        self.nodes = nodes
        self.collection = collection
        self.issues = issues


@fieldwise_init
struct ParsePolicy(ImplicitlyCopyable):
    var limits: ParseLimits
    var errors: SchemaErrorMode
    var unknown_fields: UnknownFields
    var duplicate_fields: DuplicateFields


struct SchemaPolicy(ImplicitlyCopyable):
    """Independent schema/JSON depth and per-invocation text/pattern limits."""

    var parse: ParsePolicy
    var json_depth: Int
    var string_length: Int
    var integer_digits: Int
    var pattern_steps: UInt

    def __init__(
        out self,
        parse: ParsePolicy,
        json_depth: Int,
        string_length: Int,
        integer_digits: Int,
        pattern_steps: Int,
    ) raises SchemaIssue:
        if (
            json_depth <= 0
            or string_length <= 0
            or integer_digits <= 0
            or pattern_steps <= 0
        ):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self.parse = parse
        self.json_depth = json_depth
        self.string_length = string_length
        self.integer_digits = integer_digits
        self.pattern_steps = UInt(pattern_steps)

    def __init__(
        out self,
        parse: ParsePolicy,
        json_depth: Int,
        string_length: Int,
        integer_digits: Int,
        pattern_steps: UInt,
    ) raises SchemaIssue:
        if (
            json_depth <= 0
            or string_length <= 0
            or integer_digits <= 0
            or pattern_steps == 0
        ):
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self.parse = parse
        self.json_depth = json_depth
        self.string_length = string_length
        self.integer_digits = integer_digits
        self.pattern_steps = pattern_steps


struct ParseContext(Movable):
    var policy: ParsePolicy
    var _issues: Optional[PreparedBytePool]
    var _visits: Int
    var _issues_used: Int
    var _schema_policy: Optional[SchemaPolicy]
    var _pattern_used: UInt
    var _root: Optional[SharedSlot[_ContextCounts]]
    var _path: Optional[_ContextPathRef]
    var _storage: Optional[_ContextStorage]
    var _depth: Int
    var _ordinary_memory: Optional[PreparedMemory]
    var _ordinary_path: Optional[PreparedValues[IssueSegment]]

    def __init__(out self, *, unsafe_blank: ParsePolicy):
        self.policy = unsafe_blank
        self._issues = None
        self._visits = 0
        self._issues_used = 0
        self._schema_policy = None
        self._pattern_used = 0
        self._root = None
        self._path = None
        self._storage = None
        self._depth = 1
        self._ordinary_memory = None
        self._ordinary_path = None

    def __init__(
        out self,
        policy: ParsePolicy,
        issues: PreparedBytePool,
        *,
        ordinary: Bool = True,
    ) raises MemoryError:
        self = Self(unsafe_blank=policy)
        self._issues = issues.try_clone()
        if ordinary:
            # The byte service's inventory is itself held in the caller's
            # selected control region. Retain that exact authority, never a
            # fresh/default allocator, for ordinary context records.
            var header = issues._inventory._unsafe_header
            var gate = _Gate(header)
            _retain(header)
            _ = gate^
            self._ordinary_memory = PreparedMemory(unsafe_header=header)
            self._root = (
                self._ordinary_memory.value()
                .reserve[_ContextCounts]()
                .initialize(_ContextCounts())
                .share()
            )

    def __init__(
        out self, policy: SchemaPolicy, issues: PreparedBytePool
    ) raises MemoryError:
        self = Self(policy.parse, issues)
        self._schema_policy = policy

    def __init__(
        out self,
        policy: ParsePolicy,
        issues: PreparedBytePool,
        memory: PreparedMemory,
    ) raises MemoryError:
        self = Self(policy, issues, ordinary=False)
        self._ordinary_memory = memory.try_clone()
        self._root = (
            memory.reserve[_ContextCounts]()
            .initialize(_ContextCounts())
            .share()
        )

    def __init__(
        out self,
        policy: SchemaPolicy,
        issues: PreparedBytePool,
        memory: PreparedMemory,
    ) raises MemoryError:
        self = Self(policy.parse, issues, memory)
        self._schema_policy = policy

    def __init__(
        out self, policy: ParsePolicy, memory: PreparedMemory
    ) raises MemoryError:
        self = Self(unsafe_blank=policy)
        self._ordinary_memory = memory.try_clone()
        self._root = (
            memory.reserve[_ContextCounts]()
            .initialize(_ContextCounts())
            .share()
        )

    def __init__(
        out self, policy: SchemaPolicy, memory: PreparedMemory
    ) raises MemoryError:
        self = Self(policy.parse, memory)
        self._schema_policy = policy

    @staticmethod
    def _prepared(
        policy: ParsePolicy,
        schema: Optional[SchemaPolicy],
        var storage: _ContextStorage,
    ) raises MemoryError -> Self:
        var result = Self(unsafe_blank=policy)
        if storage.issues:
            result._issues = storage.issues.value().try_clone()
        result._schema_policy = schema
        result._root = storage.root()
        result._path = storage.path(None, None)
        result._storage = storage^
        return result^

    def is_prepared(self) -> Bool:
        return Bool(self._storage)

    def issue_memory(self) raises MemoryError -> Optional[PreparedIssueMemory]:
        if self._storage and self._storage.value().issue_memory:
            return self._storage.value().issue_memory.value().try_clone()
        return None

    def try_clone(self) raises MemoryError -> Self:
        return self._try_clone(0)

    def _try_clone(self, extra_path: Int) raises MemoryError -> Self:
        var result = Self(unsafe_blank=self.policy)
        if self._issues:
            result._issues = self._issues.value().try_clone()
        result._schema_policy = self._schema_policy
        if self._root:
            result._root = self._root.value().try_clone()
        if self._storage:
            result._path = self._path.value().try_clone()
            result._storage = self._storage.value().try_clone()
        elif self._ordinary_memory:
            result._ordinary_memory = self._ordinary_memory.value().try_clone()
            if self._ordinary_path:
                var target = _checked_add(self.path_count(), extra_path)
                var path = PreparedValues[IssueSegment](
                    self._ordinary_memory.value(), target
                )
                for index in range(self.path_count()):
                    path.append(self.path_segment(index).try_clone())
                result._ordinary_path = path^
        result._depth = self._depth
        return result^

    def descend(self) raises SchemaIssue -> Self:
        if self._depth == Int.max:
            raise SchemaIssue.demand(
                SchemaResource.Depth, self.policy.limits.depth, Int.max
            )
        try:
            var result = self.try_clone()
            result._depth += 1
            return result^
        except error:
            raise SchemaIssue.backing(error)

    def child(self, var segment: IssueSegment) raises SchemaIssue -> Self:
        if self._depth == Int.max:
            raise SchemaIssue.demand(
                SchemaResource.Depth, self.policy.limits.depth, Int.max
            )
        if (
            self._storage
            and self.path_count() >= self._storage.value().segments
        ):
            raise SchemaIssue.limit(SchemaResource.Depth)
        try:
            var result = self._try_clone(0 if self._storage else 1)
            if self._storage:
                result._path = self._storage.value().path(self._path, segment^)
            else:
                if not result._ordinary_path:
                    result._ordinary_path = PreparedValues[IssueSegment](
                        result._ordinary_memory.value(), 1
                    )
                else:
                    var required = _checked_add(self.path_count(), 1)
                    var cap = result._ordinary_path.value().capacity()
                    if required > cap:
                        var grown = required
                        if cap <= Int.max // 2:
                            grown = max(required, cap * 2)
                        try:
                            result._ordinary_path.value().reserve_capacity(
                                result._ordinary_memory.value(), grown
                            )
                        except error:
                            if grown > required:
                                result._ordinary_path.value().reserve_capacity(
                                    result._ordinary_memory.value(), required
                                )
                            else:
                                raise error^
                result._ordinary_path.value().append(segment^)
            result._depth = self._depth + 1
            return result^
        except error:
            if error.code == MemoryError.NoSlot and self._storage:
                raise SchemaIssue.limit(SchemaResource.ContextPaths)
            if error.code == MemoryError.ValueTooLarge:
                raise SchemaIssue.limit(SchemaResource.Depth)
            raise SchemaIssue.backing(error)

    def path_count(self) -> Int:
        if self._path:
            return self._path.value().count()
        if self._ordinary_path:
            return len(self._ordinary_path.value())
        return 0

    def path_segment(
        self, index: Int
    ) raises MemoryError -> ref[self] IssueSegment:
        if self._path:
            ref segment = self._path.value().at(index)
            return Pointer[IssueSegment, origin_of(self)](
                unsafe_from_address=Int(Pointer(to=segment))
            )[]
        if self._ordinary_path:
            ref segment = self._ordinary_path.value().get(index)
            return Pointer[IssueSegment, origin_of(self)](
                unsafe_from_address=Int(Pointer(to=segment))
            )[]
        raise MemoryError(MemoryError.InvalidRange)

    def visit(mut self) raises SchemaIssue:
        if self._root:
            if self._depth > self.policy.limits.depth:
                raise SchemaIssue.demand(
                    SchemaResource.Depth, self.policy.limits.depth, self._depth
                )
            var pointer = self._root.value()._unsafe_mut_pointer()
            var lock = _ContextGate(
                Pointer(to=self._root.value()), Pointer(to=pointer[].gate)
            )
            with lock:
                if pointer[].nodes == Int.max:
                    raise SchemaIssue.demand(
                        SchemaResource.Steps, self.policy.limits.nodes, Int.max
                    )
                pointer[].nodes += 1
                if pointer[].nodes > self.policy.limits.nodes:
                    raise SchemaIssue.demand(
                        SchemaResource.Steps,
                        self.policy.limits.nodes,
                        pointer[].nodes,
                    )
            return
        if self._visits >= self.policy.limits.nodes:
            raise SchemaIssue(
                SchemaIssueKind.node_limit,
                0,
                self.policy.limits.nodes,
                self._visits + 1,
            )
        self._visits += 1

    def fresh(self) raises MemoryError -> Self:
        """Start independent invocation budgets over the same prepared owners.
        """
        if self._storage:
            return Self._prepared(
                self.policy,
                self._schema_policy,
                self._storage.value().try_clone(),
            )
        if self._ordinary_memory:
            var result = Self(self.policy, self._ordinary_memory.value())
            if self._issues:
                result._issues = self._issues.value().try_clone()
            result._schema_policy = self._schema_policy
            return result^
        if self._schema_policy:
            if self._issues:
                return Self(self._schema_policy.value(), self._issues.value())
        if self._issues:
            return Self(self.policy, self._issues.value())
        raise MemoryError(MemoryError.MissingRuntimeStorage)

    def charge_pattern(mut self, steps: Int) raises SchemaIssue:
        if steps < 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        self.charge_pattern(UInt(steps))

    @staticmethod
    def _checked_pattern_charge(
        spent: UInt, demand: UInt, maximum: UInt
    ) raises SchemaIssue -> UInt:
        if demand > UInt.max - spent:
            raise SchemaIssue.demand_unsigned(
                SchemaResource.PatternSteps, maximum, UInt.max
            )
        var observed = spent + demand
        if observed > maximum:
            raise SchemaIssue.demand_unsigned(
                SchemaResource.PatternSteps, maximum, observed
            )
        return observed

    def charge_pattern(mut self, steps: UInt) raises SchemaIssue:
        if self._root and self._schema_policy:
            var pointer = self._root.value()._unsafe_mut_pointer()
            var maximum = self._schema_policy.value().pattern_steps
            var lock = _ContextGate(
                Pointer(to=self._root.value()), Pointer(to=pointer[].gate)
            )
            with lock:
                pointer[].pattern = Self._checked_pattern_charge(
                    pointer[].pattern, steps, maximum
                )
            return
        if case .some(ref policy) = self._schema_policy:
            self._pattern_used = Self._checked_pattern_charge(
                self._pattern_used, steps, policy.pattern_steps
            )

    def issue_used(self) -> Int:
        if not self._root:
            return self._issues_used
        var pointer = self._root.value()._unsafe_mut_pointer()
        var lock = _ContextGate(
            Pointer(to=self._root.value()), Pointer(to=pointer[].gate)
        )
        with lock:
            return pointer[].issues

    def issue_budget(self) raises MemoryError -> IssueBudget:
        return IssueBudget.from_context(self)

    def issue_available(self) raises SchemaIssue:
        if self.issue_used() >= self.policy.limits.issues:
            raise SchemaIssue(SchemaIssueKind.issue_limit)

    def record_precounted(mut self, before: Int, count: Int) raises SchemaIssue:
        if before < 0 or count < 0:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        if self._root:
            var pointer = self._root.value()._unsafe_mut_pointer()
            var lock = _ContextGate(
                Pointer(to=self._root.value()), Pointer(to=pointer[].gate)
            )
            with lock:
                var already = max(0, pointer[].issues - before)
                var added = max(0, count - already)
                if added > Int.max - pointer[].issues:
                    raise SchemaIssue(SchemaIssueKind.issue_limit)
                pointer[].issues += added
                if pointer[].issues > self.policy.limits.issues:
                    raise SchemaIssue(SchemaIssueKind.issue_limit)
        else:
            var added = max(0, count - max(0, self._issues_used - before))
            if added > Int.max - self._issues_used:
                raise SchemaIssue(SchemaIssueKind.issue_limit)
            self._issues_used += added
            if self._issues_used > self.policy.limits.issues:
                raise SchemaIssue(SchemaIssueKind.issue_limit)

    def reserve_issue(mut self) raises SchemaIssue -> PreparedBytes:
        if not self._issues:
            raise SchemaIssue.backing(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        if self._root:
            var pointer = self._root.value()._unsafe_mut_pointer()
            var lock = _ContextGate(
                Pointer(to=self._root.value()), Pointer(to=pointer[].gate)
            )
            with lock:
                if pointer[].issues >= self.policy.limits.issues:
                    raise SchemaIssue(
                        SchemaIssueKind.issue_limit,
                        0,
                        self.policy.limits.issues,
                        min(Int.max - 1, pointer[].issues) + 1,
                    )
                try:
                    var issue = self._issues.value().checkout()
                    pointer[].issues += 1
                    return issue^
                except error:
                    raise SchemaIssue.backing(error)
        if self._issues_used >= self.policy.limits.issues:
            raise SchemaIssue(
                SchemaIssueKind.issue_limit,
                0,
                self.policy.limits.issues,
                min(Int.max - 1, self._issues_used) + 1,
            )
        try:
            var path = self._issues.value().checkout()
            self._issues_used += 1
            return path^
        except error:
            raise SchemaIssue.backing(error)
