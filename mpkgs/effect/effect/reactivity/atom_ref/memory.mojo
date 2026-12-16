"""Retained caller-selected source, permit, recipe and cleanup authorities."""
from ...concurrent.subscription_ref import SubscriptionRefMemory
from ...concurrent.semaphore import SemaphoreMemory
from ...scope.execution import PreparedScopedExecution
from ...memory.storage import PreparedMemory, MemoryError
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from .errors import AtomRefError


@fieldwise_init
struct AtomRefMemory[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var values: SubscriptionRefMemory[Self.A]
    var mutation: SemaphoreMemory
    var recipes: PreparedMemory
    var allocator: PreparedMemory
    var execution: PreparedScopedExecution[AtomRefError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[SubscriptionRefMemory[Self.A]]()
        require_owned_capture[SemaphoreMemory]()
        require_owned_capture[PreparedScopedExecution[AtomRefError]]()

    @staticmethod
    def new(
        values: SubscriptionRefMemory[Self.A],
        mutation: SemaphoreMemory,
        recipes: PreparedMemory,
        allocator: PreparedMemory,
        execution: PreparedScopedExecution[AtomRefError],
    ) raises MemoryError -> Self:
        return Self(
            values.try_clone(),
            mutation.try_clone(),
            recipes.try_clone(),
            allocator.try_clone(),
            execution.try_clone(),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self.new(
            self.values,
            self.mutation,
            self.recipes,
            self.allocator,
            self.execution,
        )
