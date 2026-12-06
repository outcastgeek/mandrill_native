"""Shared invocation issue accounting over the same selected context root."""
from ._context_state import _ContextCounts, _ContextGate
from .issue import SchemaIssue, SchemaResource
from .context import ParseContext
from .validation_pool import PreparedJsonValidationPool, scan_issue_owned
from ..memory.storage import PreparedMemory, SharedSlot, MemoryError


@fieldwise_init
struct IssueBudget(Movable):
    var _root: SharedSlot[_ContextCounts]
    var _maximum: Int
    var _validation: Optional[PreparedJsonValidationPool]
    var _memory: Optional[PreparedMemory]

    @staticmethod
    def new(maximum: Int, memory: PreparedMemory) raises MemoryError -> Self:
        if maximum <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        return Self(
            memory.reserve[_ContextCounts]()
            .initialize(_ContextCounts())
            .share(),
            maximum,
            None,
            memory.try_clone(),
        )

    @staticmethod
    def from_context(context: ParseContext) raises MemoryError -> Self:
        if not context._root:
            raise MemoryError(MemoryError.MissingRuntimeStorage)
        var validation: Optional[PreparedJsonValidationPool] = None
        var memory: Optional[PreparedMemory] = None
        if context._storage and context._storage.value().json_validation:
            validation = (
                context._storage.value().json_validation.value().try_clone()
            )
        if context._ordinary_memory:
            memory = context._ordinary_memory.value().try_clone()
        elif context._storage and context._storage.value().memory:
            memory = context._storage.value().memory.value().try_clone()
        return Self(
            context._root.value().try_clone(),
            context.policy.limits.issues,
            validation^,
            memory^,
        )

    def try_clone(self) raises MemoryError -> Self:
        var validation: Optional[PreparedJsonValidationPool] = None
        var memory: Optional[PreparedMemory] = None
        if self._validation:
            validation = self._validation.value().try_clone()
        if self._memory:
            memory = self._memory.value().try_clone()
        return Self(self._root.try_clone(), self._maximum, validation^, memory^)

    def used(self) -> Int:
        var pointer = self._root._unsafe_mut_pointer()
        var lock = _ContextGate(
            Pointer(to=self._root), Pointer(to=pointer[].gate)
        )
        with lock:
            return pointer[].issues

    def available(self) raises SchemaIssue:
        if self.used() >= self._maximum:
            raise SchemaIssue.limit(SchemaResource.Issues)

    def record_precounted(mut self, before: Int, count: Int) raises SchemaIssue:
        if before < 0 or count < 0:
            raise SchemaIssue.limit(SchemaResource.Issues)
        var pointer = self._root._unsafe_mut_pointer()
        var lock = _ContextGate(
            Pointer(to=self._root), Pointer(to=pointer[].gate)
        )
        with lock:
            var added = max(0, count - max(0, pointer[].issues - before))
            if added > Int.max - pointer[].issues:
                raise SchemaIssue.limit(SchemaResource.Issues)
            pointer[].issues += added
            if pointer[].issues > self._maximum:
                raise SchemaIssue.limit(SchemaResource.Issues)

    def record(mut self, before: Int, issue: SchemaIssue) raises SchemaIssue:
        var count: Int
        if self._validation:
            count = self._validation.value().count_issue(issue)
        elif self._memory:
            count = scan_issue_owned(issue, self._memory.value()).count
        else:
            raise SchemaIssue.backing(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        self.record_precounted(before, count)
