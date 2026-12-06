"""Move-only key and bounded environment shared by partitioned fixtures."""
from effect.core.outcome import (
    Defect,
    FailurePolicy,
    Finalization,
    ProviderFailure,
    Refusal,
)
from effect.concurrent.semaphore import SemaphoreError
from effect.memory.storage import HasMemory, MemoryError, PreparedMemory


@fieldwise_init
struct Key(Movable):
    # Deliberately has no Copyable conformance.
    var identity: Int

    def __eq__(self, other: Self) -> Bool:
        return self.identity == other.identity

    def __lt__(self, other: Self) -> Bool:
        return self.identity < other.identity


@fieldwise_init
struct Environment(HasMemory):
    var work: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work


struct Errors(FailurePolicy):
    comptime E = SemaphoreError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return Self.E(Self.E.memory_refused, MemoryError(reason.code))

    def interruption(self) -> Self.E:
        return Self.E(Self.E.interrupted, None)

    def defect(self, var reason: Defect) -> Self.E:
        return Self.E(Self.E.driver_lost, None)

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return Self.E(Self.E.driver_lost, None)

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        return Self.E(Self.E.accounting_violation, None)


def less(left: Key, right: Key) -> Bool:
    return left.identity < right.identity
