"""Checked owners for evaluator, status, commit and scoped derived execution."""
from ...core.computation import HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.layout import MemoryLayout
from ...concurrent.subscription_ref import SubscriptionRefMemory
from ...concurrent.semaphore import SemaphoreMemory
from ...scope.execution import PreparedScopedExecution
from ..async_result import AsyncResult
from .errors import AtomError


struct AtomMemory[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var status: SubscriptionRefMemory[AsyncResult[Self.A, AtomError[Self.E]]]
    var commit: SemaphoreMemory
    var evaluators: PreparedMemory
    var recipes: PreparedMemory
    var allocator: PreparedMemory
    var observations: UInt
    var execution: PreparedScopedExecution[AtomError[Self.E]]

    def __init__(
        out self,
        var status: SubscriptionRefMemory[
            AsyncResult[Self.A, AtomError[Self.E]]
        ],
        var commit: SemaphoreMemory,
        var evaluators: PreparedMemory,
        var recipes: PreparedMemory,
        var allocator: PreparedMemory,
        observations: UInt,
        var execution: PreparedScopedExecution[AtomError[Self.E]],
    ):
        self.status = status^
        self.commit = commit^
        self.evaluators = evaluators^
        self.recipes = recipes^
        self.allocator = allocator^
        self.observations = observations
        self.execution = execution^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def new(
        status: SubscriptionRefMemory[AsyncResult[Self.A, AtomError[Self.E]]],
        commit: SemaphoreMemory,
        evaluators: PreparedMemory,
        recipes: PreparedMemory,
        allocator: PreparedMemory,
        observations: UInt,
        execution: PreparedScopedExecution[AtomError[Self.E]],
    ) raises MemoryError -> Self:
        return Self(
            status.try_clone(),
            commit.try_clone(),
            evaluators.try_clone(),
            recipes.try_clone(),
            allocator.try_clone(),
            observations,
            execution.try_clone(),
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self.new(
            self.status,
            self.commit,
            self.evaluators,
            self.recipes,
            self.allocator,
            self.observations,
            self.execution,
        )

    @staticmethod
    def evaluator_layout[F: Movable & Deinitable]() -> MemoryLayout:
        return MemoryLayout.of[F]()
