from std.atomic import Atomic
from std.testing import assert_equal
from effect.memory.buffer import PreparedValues
from effect.memory.storage import PreparedMemory, SharedSlot
from effect.memory.storage import MemoryError
from effect.core.capture import UnsafeAuditedCapture


struct Drops(Movable):
    var value: Atomic[Int64]

    def __init__(out self):
        self.value = Atomic[Int64](0)


@fieldwise_init
struct Payload(Movable, UnsafeAuditedCapture):
    var count: SharedSlot[Drops]
    var value: Int

    @staticmethod
    def audit_capture():
        # The immutable identity and counted atomic-only drop probe are owned.
        pass

    def __deinit__(deinit self):
        _ = self.count._unsafe_mut_pointer()[].value.fetch_add(1)


def main() raises:
    var controls = PreparedMemory(1, 256)
    var drops = controls.reserve[Drops]().initialize(Drops()).share()
    var memory = PreparedMemory(8, 256)
    var values = PreparedValues[Payload](memory, 5)
    assert_equal(values.capacity(), 5)
    for index in range(5):
        values.append(Payload(drops.try_clone(), index))
    assert_equal(len(values), 5)
    assert_equal(values.get(2).value, 2)
    var first = values.pop_front()
    var front = first.take()
    assert_equal(front.value, 0)
    _ = front^
    var last = values.pop()
    var back = last.take()
    assert_equal(back.value, 4)
    _ = back^
    assert_equal(len(values), 3)
    assert_equal(values.get(0).value, 1)
    values.truncate(1)
    assert_equal(drops.value().value.load(), 4)
    _ = values^
    assert_equal(drops.value().value.load(), 5)
    assert_equal(memory.usage().active, 0)
    var numbers = PreparedValues[Int](memory, 3)
    numbers.append(3)
    numbers.append(1)
    numbers.append(2)
    var span = numbers.mutable_span()
    span[0] = 7
    _ = span
    assert_equal(numbers.get(0), 7)
    assert_equal(len(numbers.as_span()), 3)
    numbers.truncate(0)
    assert_equal(len(numbers), 0)
    _ = numbers^
    assert_equal(memory.usage().active, 0)
    var empty = PreparedValues[Int](memory, 0)
    assert_equal(len(empty.as_span()), 0)
    assert_equal(len(empty.mutable_span()), 0)
    grow()
    print(
        "typed buffer: runtime capacity, move-only FIFO/LIFO, exact suffix"
        " drops, origin-bound spans and retirement passed"
    )


def grow() raises:
    var controls = PreparedMemory(1, 256)
    var drops = controls.reserve[Drops]().initialize(Drops()).share()
    var memory = PreparedMemory(3, 128)
    var values = PreparedValues[Payload](memory, 3)
    for index in range(3):
        values.append(Payload(drops.try_clone(), index))
    var blocker = memory.allocate_bytes(128)
    var attempts = memory.usage().attempts
    values.reserve_capacity(memory, 3)
    assert_equal(memory.usage().attempts, attempts)
    var code = 0
    try:
        values.reserve_capacity(memory, 8)
    except error:
        code = error.code
    assert_equal(code, MemoryError.NoSlot)
    assert_equal(values.capacity(), 3)
    assert_equal(len(values), 3)
    assert_equal(values.get(0).value, 0)
    assert_equal(values.get(2).value, 2)
    assert_equal(drops.value().value.load(), 0)
    _ = blocker^
    values.reserve_capacity(memory, 8)
    assert_equal(values.capacity(), 8)
    assert_equal(len(values), 3)
    assert_equal(drops.value().value.load(), 0)
    for index in range(3):
        var next = values.pop_front()
        var value = next.take()
        assert_equal(value.value, index)
        _ = value^
    assert_equal(drops.value().value.load(), 3)
    _ = values^
    assert_equal(memory.usage().active, 0)
