"""Exact R-backed byte ownership bridge to the existing persistence capability."""
from std.sys import size_of
from ...encoding.bytes import PreparedBytePool, SharedPreparedBytes, ByteBuffer
from ...memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    MemoryError,
    _checked_add,
)


struct _PersistenceBytes:
    pass


def shared_bytes(
    input: Span[mut=False, UInt8, _], memory: PreparedMemory
) raises MemoryError -> SharedPreparedBytes:
    # The single occupied cell is this result's actual lifetime, not a separate
    # fixed application quota. Every metadata and payload allocation uses R.
    var shape = Partition[_PersistenceBytes](1, size_of[ByteBuffer]())
    var total = _checked_add(
        PreparedMemory.storage_bytes(0, 0), shape.storage_bytes()
    )
    var plan = MemoryPlan(total, backing=memory)
    var cells = plan.partition(shape)
    var pool = PreparedBytePool(cells^, memory, memory, len(input))
    var bytes = pool.checkout()
    bytes.extend(input)
    return bytes^.share(memory)
