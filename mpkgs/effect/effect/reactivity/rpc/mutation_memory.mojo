"""Caller-selected mutation controls; retaining these prepares no new bank."""
from std.builtin.rebind import rebind_var
from .capability import ReactiveRpcClient, ReactiveRpcMiddleware
from .mutation_mode import (
    MutationMode,
    PlainMutation,
    MiddlewareMutation,
    _none,
)
from ...core.computation import EffectConstruction
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.cleanup import PreparedCleanupConfig
from ...memory.storage import MemoryError


@fieldwise_init
struct MutationMemory[F: MutationMode](Movable, UnsafeAuditedCapture):
    var construction: EffectConstruction[
        Self.F.Error, Self.F.Client.Environment
    ]
    var cleanup: PreparedCleanupConfig[Self.F.Error]
    var client: Self.F.Client.Memory
    var after_capacity: Optional[def(MemoryError) thin -> Self.F.AfterError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F.Error]()
        require_owned_capture[Self.F.AfterError]()
        require_owned_capture[Self.F.Client.Memory]()
        # after_capacity is an environment-free thin pointer, never a borrow.

    @staticmethod
    def try_new(
        construction: EffectConstruction[
            Self.F.Error, Self.F.Client.Environment
        ],
        cleanup: PreparedCleanupConfig[Self.F.Error],
        client: Self.F.Client.Memory,
    ) raises MemoryError -> Self where not Self.F.has_after:
        return Self(
            construction.try_clone(),
            cleanup.try_clone(),
            client.try_clone(),
            None,
        )

    @staticmethod
    def try_new(
        construction: EffectConstruction[
            Self.F.Error, Self.F.Client.Environment
        ],
        cleanup: PreparedCleanupConfig[Self.F.Error],
        client: Self.F.Client.Memory,
        after: EffectConstruction[Self.F.AfterError, Self.F.Client.Environment],
    ) raises MemoryError -> Self:
        return Self(
            construction.try_clone(),
            cleanup.try_clone(),
            client.try_clone(),
            Optional(after._on_memory),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.construction.try_clone(),
            self.cleanup.try_clone(),
            self.client.try_clone(),
            self.after_capacity.copy(),
        )


comptime RpcMutationMemory[C: ReactiveRpcClient] = MutationMemory[
    PlainMutation[C]
]
comptime RpcMiddlewareMutationMemory[C: ReactiveRpcMiddleware] = MutationMemory[
    MiddlewareMutation[C]
]
