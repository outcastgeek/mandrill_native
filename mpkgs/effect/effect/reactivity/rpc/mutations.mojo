"""Cold remote mutations preserve acknowledged commit status through invalidation."""
from .capability import ReactiveRpcClient, ReactiveRpcMiddleware
from .mutation_mode import MutationMode, PlainMutation, MiddlewareMutation
from .mutation_memory import MutationMemory
from .mutation_runtime import Invocation, execute, validate_bound
from ..invalidation import (
    InvalidationRegistry,
    InvalidationKeys,
    InvalidationKey,
)
from ...rpc.definition import RpcCallId
from ...core.computation import Effect
from ...memory.storage import PreparedMemory, MemoryError


@fieldwise_init
struct MutationAtom[F: MutationMode](Movable):
    var client: Self.F.Client
    var registry: InvalidationRegistry
    var affected: InvalidationKeys

    @staticmethod
    def new(
        var client: Self.F.Client,
        var registry: InvalidationRegistry,
        affected: Span[mut=False, InvalidationKey, _],
        keys: PreparedMemory,
        limit: Int,
        bytes_per_key: Int,
    ) raises MemoryError -> Self:
        return Self(
            client^,
            registry^,
            InvalidationKeys.prepare(affected, keys, limit, bytes_per_key),
        )

    @staticmethod
    def new_with_memory(
        var client: Self.F.Client,
        var registry: InvalidationRegistry,
        var affected: InvalidationKeys,
    ) -> Self:
        return Self(client^, registry^, affected^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.client.try_clone(),
            self.registry.try_clone(),
            self.affected.try_clone(),
        )

    def execute_with_storage(
        self,
        memory: MutationMemory[Self.F],
        var request: Self.F.Client.Request,
        var call: RpcCallId,
        var metadata: Self.F.Client.Metadata,
    ) -> Effect[
        Self.F.Client.Response, Self.F.Error, Self.F.Client.Environment
    ]:
        if not self.registry.has_stored_invalidation():
            return .construction_refused(
                memory.construction,
                MemoryError(MemoryError.MissingRuntimeStorage),
            )
        var registry: InvalidationRegistry
        var affected: InvalidationKeys
        var retained: MutationMemory[Self.F]
        try:
            registry = self.registry.try_clone()
            affected = self.affected.try_clone()
            retained = memory.try_clone()
        except error:
            return .construction_refused(memory.construction, error^)
        var client = Self.F.call(
            self.client, memory.client, request^, call^, metadata^
        )
        var invalidation = registry.invalidate_keys[Self.F.Client.Environment](
            affected^
        )
        try:
            validate_bound(memory.cleanup, client._unsafe_cleanup_bound)
            validate_bound(memory.cleanup, invalidation._unsafe_cleanup_bound)
        except error:
            return .construction_refused(memory.construction, error^)
        var after: Self.F.After
        try:
            after = Self.F.after_handler(
                self.client, memory.construction.memory()
            )
        except error:
            return .construction_refused(memory.construction, error^)
        return execute(
            Invocation[Self.F](client^, invalidation^, after^, retained^)
        )

    def execute(
        self,
        memory: MutationMemory[Self.F],
        var request: Self.F.Client.Request,
        var call: RpcCallId,
        var metadata: Self.F.Client.Metadata,
    ) -> Effect[
        Self.F.Client.Response, Self.F.Error, Self.F.Client.Environment
    ]:
        return self.execute_with_storage(memory, request^, call^, metadata^)


comptime RpcMutationAtom[C: ReactiveRpcClient] = MutationAtom[PlainMutation[C]]
comptime RpcMiddlewareMutationAtom[C: ReactiveRpcMiddleware] = MutationAtom[
    MiddlewareMutation[C]
]
