from effect.concurrent.queue import (
    HasQueue,
    PreparedQueue,
    PreparedQueueItem,
    QueueError,
    QueueCapacity,
    offer_effect,
    take_effect,
)
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from std.testing import assert_equal, assert_true


struct Errors(FailurePolicy):
    comptime E = QueueError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> QueueError:
        return QueueError(
            104,
            MemoryError(
                reason.code, reason.requested_bytes, reason.available_bytes
            ),
        )

    def interruption(self) -> QueueError:
        return QueueError(102, None)

    def provider_failure(self, reason: ProviderFailure) -> QueueError:
        return QueueError(103, None)

    def defect(self, var reason: Defect) -> QueueError:
        return QueueError(105, None)

    def finalization(self, var reason: Finalization[QueueError]) -> QueueError:
        return QueueError(106, None)


struct Environment(HasQueue):
    comptime Item = Int
    var runtime: PreparedMemory
    var controls: PreparedMemory
    var payloads: PreparedMemory
    var fifo: PreparedQueue[Int]

    def __init__(
        out self,
        operations: Int = 6,
        frames: Int = 16,
        limit: Optional[Int] = 1,
        payload_capacity: Int = 1,
    ) raises:
        self.runtime = PreparedMemory(frames, 2048)
        self.controls = PreparedMemory(operations, 512)
        var state = PreparedMemory(1, 1024)
        self.payloads = PreparedMemory(payload_capacity, 512)
        self.fifo = PreparedQueue[Int](
            state, self.payloads, QueueCapacity.from_limit(limit)
        )

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.runtime

    def queue(ref self) -> ref[self] PreparedQueue[Int]:
        return self.fifo

    def queue_operations(ref self) -> ref[self] PreparedMemory:
        return self.controls


def on_memory(error: MemoryError) -> QueueError:
    return QueueError(QueueError.memory_refused, error.copy())


def make() -> Int:
    return 42


def main() raises:
    var recipes = PreparedMemory(8, 2048)
    var env = Environment()
    var policy = Errors()
    var offer = offer_effect[Environment, on_memory](make, recipes)
    var take = take_effect[Environment, on_memory](recipes)
    assert_equal(env.queue().size_now(), 0)
    var unfunded = Environment(frames=0)
    var refused_run = offer.run(unfunded, policy)
    var code = 0
    try:
        _ = refused_run^.take()
    except error:
        code = error.code
        assert_equal(error.memory.value().code, MemoryError.NoSlot)
    assert_equal(code, QueueError.memory_refused)
    assert_equal(unfunded.queue().size_now(), 0)
    assert_equal(unfunded.queue_operations().usage().active, 0)
    var offered = offer.run(env, policy)
    assert_true(offered.is_success())
    var taken = take.run(env, policy)
    var held = taken^.take()
    assert_equal(held.value(), 42)
    var refused = offer.run(env, policy)
    code = 0
    try:
        _ = refused^.take()
    except error:
        code = error.code
        if case .some(reason) = error.memory:
            assert_equal(reason.code, MemoryError.NoSlot)
    assert_equal(code, 104)
    _ = held^
    assert_true(offer.run(env, policy).is_success())
    var retried = take.run(env, policy)
    var recovered = retried^.take()
    assert_equal(recovered^.into_inner(), 42)
    var separate = Environment()
    assert_equal(separate.queue().size_now(), 0)
    assert_true(offer.run(separate, policy).is_success())
    assert_equal(separate.queue().size_now(), 1)
    assert_equal(env.queue().size_now(), 0)
    print(
        "reusable Effect resolves queue from R, raw refusal classifies once,"
        " recovery passed"
    )
