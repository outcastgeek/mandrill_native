"""Close ticket intake while preserving the accepted FIFO work."""

from effect.concurrent.queue import (
    HasQueue,
    PreparedQueue,
    QueueCapacity,
    BoundedQueueCapacity,
    QueueShutdown,
    QueueError,
    offer_effect,
    take_effect,
    size_effect,
    shutdown_effect,
)
from effect.core.computation import EffectConstruction
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import PreparedMemory, MemoryError


@fieldwise_init
struct Ticket(Movable):
    var number: Int


@fieldwise_init
struct Intake(HasQueue):
    comptime Item = Ticket
    var work: PreparedMemory
    var operations: PreparedMemory
    var tickets: PreparedQueue[Ticket]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work

    def queue_operations(ref self) -> ref[self] PreparedMemory:
        return self.operations

    def queue(ref self) -> ref[self] PreparedQueue[Ticket]:
        return self.tickets


def capacity(error: MemoryError) -> QueueError:
    return QueueError(QueueError.memory_refused, error.copy())


@fieldwise_init
struct Errors(FailurePolicy):
    comptime E = QueueError

    def refusal(self, var reason: Refusal) -> QueueError:
        return capacity(reason.memory_error())

    def interruption(self) -> QueueError:
        return QueueError(QueueError.interrupted, None)

    def provider_failure(self, reason: ProviderFailure) -> QueueError:
        return QueueError(QueueError.driver_lost, None)

    def defect(self, var reason: Defect) -> QueueError:
        return QueueError(QueueError.driver_lost, None)

    def finalization(self, var reason: Finalization[QueueError]) -> QueueError:
        return QueueError(QueueError.driver_lost, None)


def next_ticket() -> Ticket:
    return Ticket(1001)


def main() raises:
    var recipes = PreparedMemory(16, 4096)
    var state = PreparedMemory(1, 2048)
    var payloads = PreparedMemory(2, 512)
    var fifo = PreparedQueue[Ticket](
        state,
        payloads,
        QueueCapacity.bounded(BoundedQueueCapacity(2)),
    )
    var intake = Intake(PreparedMemory(16, 4096), PreparedMemory(4, 512), fifo^)
    var construction = EffectConstruction[QueueError, Intake](
        recipes.try_clone(),
        capacity,
    )
    var offer = offer_effect[Intake](next_ticket, construction)
    var size = size_effect[Intake](construction)
    var close = shutdown_effect[Intake](QueueShutdown.drain, construction)
    var take = take_effect[Intake](construction)
    try:
        _ = offer.run(intake, Errors()).take()
        print("Tickets accepted:", size.run(intake, Errors()).take())
        _ = close.run(intake, Errors()).take()
        var held = take.run(intake, Errors()).take()
        var ticket = held^.into_inner()
        print("Processing ticket:", ticket.number)
        print("Tickets remaining:", size.run(intake, Errors()).take())
    except error:
        print("Ticket intake failed:", error)
