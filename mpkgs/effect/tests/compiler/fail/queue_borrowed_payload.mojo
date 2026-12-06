from std.memory import ImmPointer
from effect.concurrent.queue import PreparedQueue, BoundedQueueCapacity
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext


@fieldwise_init
struct Borrowed[origin: ImmOrigin](Movable):
    var value: ImmPointer[Int, Self.origin]


def main() raises:
    var states = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(1, 512)
    var operations = PreparedMemory(1, 512)
    var source = 42
    var borrowed = Borrowed(Pointer(to=source).as_imm())
    var queue = PreparedQueue[type_of(borrowed)](
        states, payloads, BoundedQueueCapacity(1)
    )
    var offer = queue.offer_value(borrowed^, operations)
    var context = RunContext()
    # expected-error: stored capture contains a borrowed reference or opaque field
    _ = offer.poll(context)
