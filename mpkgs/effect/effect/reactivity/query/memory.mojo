"""Caller-provisioned query descriptions, readers, and complete outcome owners."""
from std.sys import size_of
from .errors import ReactiveQueryError
from .state import QueryState
from ..invalidation import InvalidationKey
from ...cache.prepared_outcome import (
    PreparedOutcomePool,
    PreparedOutcomeCapacity,
)
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    Partition,
    SharedSlot,
    _checked_mul,
)
from ...memory.buffer import PreparedValues
from ...memory.layout import MemoryLayout
from ...memory.cleanup import PreparedCleanupConfig
from ...scope.execution import PreparedScopedExecution
from ...core.computation import EffectConstruction, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


struct _Control:
    pass


struct _States:
    pass


struct _Keys:
    pass


struct _KeyBytes:
    pass


struct _Evaluators:
    pass


@fieldwise_init
struct ReactiveQueryMemoryCapacity(ImplicitlyCopyable):
    var queries: Int
    var keys_per_query: Int
    var readers: Int
    var results: Int
    var errors: Int
    var cleanup_outcomes: Int
    var cleanup_entries: Int
    var evaluator_layout: MemoryLayout


def memory_error(error: MemoryError) -> ReactiveQueryError:
    return ReactiveQueryError.memory(error.copy())


@fieldwise_init
struct QueryOperations[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var states: PreparedMemory
    var outcomes: PreparedOutcomePool[Self.A, Self.E]
    var recipes: PreparedMemory
    var cleanup: PreparedCleanupConfig[ReactiveQueryError]
    var execution: PreparedScopedExecution[ReactiveQueryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def construction[
        R: HasMemory
    ](self) raises MemoryError -> EffectConstruction[ReactiveQueryError, R]:
        return EffectConstruction[ReactiveQueryError, R](
            self.recipes.try_clone(), memory_error
        )


@fieldwise_init
struct ReactiveQueryMemory[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var keys: PreparedMemory
    var key_bytes: PreparedMemory
    var keys_per_query: Int
    var evaluators: PreparedMemory
    var operations: SharedSlot[QueryOperations[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        limits: ReactiveQueryMemoryCapacity,
        recipes: PreparedMemory,
        cleanup: PreparedCleanupConfig[ReactiveQueryError],
        execution: PreparedScopedExecution[ReactiveQueryError],
    ) raises MemoryError -> Self:
        if (
            limits.queries < 0
            or limits.keys_per_query < 0
            or limits.readers < 0
            or limits.results < 0
            or limits.errors < 0
            or limits.cleanup_outcomes < 0
            or limits.cleanup_entries < 0
        ):
            raise MemoryError(MemoryError.InvalidRange)
        var control = plan.partition(
            Partition[_Control](1, size_of[QueryOperations[Self.A, Self.E]]())
        )
        var states = plan.partition(
            Partition[_States](limits.readers, size_of[QueryState[Self.A]]())
        )
        var outcomes = PreparedOutcomePool[Self.A, Self.E].prepare(
            plan,
            PreparedOutcomeCapacity(
                limits.readers,
                limits.results,
                limits.errors,
                limits.cleanup_outcomes,
                limits.cleanup_entries,
            ),
        )
        var operations = (
            control._memory.reserve[QueryOperations[Self.A, Self.E]]()
            .initialize(
                QueryOperations[Self.A, Self.E](
                    states^._seal_backing(),
                    outcomes^,
                    recipes.try_clone(),
                    cleanup.try_clone(),
                    execution.try_clone(),
                )
            )
            .share()
        )
        var keys = plan.partition(
            Partition[_Keys](
                limits.queries, size_of[PreparedValues[InvalidationKey]]()
            )
        )
        var bytes = plan.partition(
            Partition[_KeyBytes](
                limits.queries,
                max(
                    1,
                    _checked_mul(
                        limits.keys_per_query, size_of[InvalidationKey]()
                    ),
                ),
            )
        )
        var evaluators = plan.partition(
            Partition[_Evaluators](
                limits.queries,
                limits.evaluator_layout.size(),
                max(CACHE_LINE_ALIGNMENT, limits.evaluator_layout.alignment()),
            )
        )
        return Self(
            keys^._seal_backing(),
            bytes^._seal_backing(),
            limits.keys_per_query,
            evaluators^._seal_backing(),
            operations^,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.keys.try_clone(),
            self.key_bytes.try_clone(),
            self.keys_per_query,
            self.evaluators.try_clone(),
            self.operations.try_clone(),
        )
