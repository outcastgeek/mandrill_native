"""Inert query descriptions admit evaluator and key storage before input work."""
from .errors import ReactiveQueryError
from .memory import ReactiveQueryMemory, QueryOperations
from .evaluator import QueryEvaluator
from ..invalidation import (
    InvalidationRegistry,
    InvalidationKeys,
    InvalidationKey,
)
from ..async_result import AsyncResult
from ...stream.cold import Stream
from ...core.computation import Effect, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import SharedSlot, MemoryError
from ...memory.buffer import PreparedValues


@fieldwise_init
struct ReactiveQuery[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var registry: InvalidationRegistry
    var dependencies: InvalidationKeys
    var evaluate: QueryEvaluator[Self.A, Self.E, Self.R]
    var operations: SharedSlot[QueryOperations[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[InvalidationRegistry]()
        require_owned_capture[InvalidationKeys]()
        require_owned_capture[QueryEvaluator[Self.A, Self.E, Self.R]]()

    @staticmethod
    def new[
        F: def() -> Effect[Self.A, Self.E, Self.R]
    ](
        var registry: InvalidationRegistry,
        dependencies: Span[mut=False, InvalidationKey, _],
        var evaluate: F,
        memory: ReactiveQueryMemory[Self.A, Self.E],
    ) raises ReactiveQueryError -> Self:
        if not registry.has_stored_invalidation():
            raise ReactiveQueryError.memory(
                MemoryError(MemoryError.MissingRuntimeStorage)
            )
        try:
            var operations = memory.operations.try_clone()
            var frame = memory.evaluators.reserve[F]()
            var row = memory.keys.reserve[PreparedValues[InvalidationKey]]()
            var values = PreparedValues[InvalidationKey](
                memory.key_bytes, memory.keys_per_query
            )
            var keys = InvalidationKeys.from_admitted(
                dependencies, row^, values^
            )
            return Self(
                registry^,
                keys^,
                QueryEvaluator[Self.A, Self.E, Self.R].new(frame^, evaluate^),
                operations^,
            )
        except error:
            raise ReactiveQueryError.memory(error^)

    @staticmethod
    def new_with_memory[
        F: def() -> Effect[Self.A, Self.E, Self.R]
    ](
        var registry: InvalidationRegistry,
        dependencies: Span[mut=False, InvalidationKey, _],
        var evaluate: F,
        memory: ReactiveQueryMemory[Self.A, Self.E],
    ) raises ReactiveQueryError -> Self:
        return Self.new(registry^, dependencies, evaluate^, memory)

    @staticmethod
    def new[
        I: IterableOwned & Deinitable,
        F: def() -> Effect[Self.A, Self.E, Self.R],
    ](
        var registry: InvalidationRegistry,
        var dependencies: I,
        var evaluate: F,
        memory: ReactiveQueryMemory[Self.A, Self.E],
    ) raises ReactiveQueryError -> Self:
        comptime assert (
            I.IteratorOwnedType.Element == InvalidationKey
        ), "query dependencies must yield InvalidationKey"
        if not registry.has_stored_invalidation():
            raise ReactiveQueryError.memory(
                MemoryError(MemoryError.MissingRuntimeStorage)
            )
        try:
            var operations = memory.operations.try_clone()
            var frame = memory.evaluators.reserve[F]()
            var row = memory.keys.reserve[PreparedValues[InvalidationKey]]()
            var values = PreparedValues[InvalidationKey](
                memory.key_bytes, memory.keys_per_query
            )
            var keys = InvalidationKeys.from_admitted_iter(
                dependencies^, row^, values^
            )
            return Self(
                registry^,
                keys^,
                QueryEvaluator[Self.A, Self.E, Self.R].new(frame^, evaluate^),
                operations^,
            )
        except error:
            raise ReactiveQueryError.memory(error^)

    @staticmethod
    def new_with_memory[
        I: IterableOwned & Deinitable,
        F: def() -> Effect[Self.A, Self.E, Self.R],
    ](
        var registry: InvalidationRegistry,
        var dependencies: I,
        var evaluate: F,
        memory: ReactiveQueryMemory[Self.A, Self.E],
    ) raises ReactiveQueryError -> Self:
        return Self.new(registry^, dependencies^, evaluate^, memory)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.registry.try_clone(),
            self.dependencies.try_clone(),
            self.evaluate.try_clone(),
            self.operations.try_clone(),
        )

    def stream(
        self,
    ) -> Stream[AsyncResult[Self.A, Self.E], ReactiveQueryError, Self.R]:
        from .runtime import query_stream

        return query_stream(self)
