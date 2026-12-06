"""Copy a validated typed stable key into a caller-prepared encoded byte cell."""
from ..data.primary_key import KeyDomain, StableKey
from ..encoding.bytes import PreparedBytePool, SharedPreparedBytes, ByteBuffer
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    _checked_add,
)
from std.sys import size_of


struct _ByteCell:
    pass


def copy_store_bytes(
    bytes: Span[mut=False, UInt8, _], memory: PreparedMemory
) raises MemoryError -> SharedPreparedBytes:
    """Freeze a known-size value in selected R storage without a logical quota.
    """
    var shape = Partition[_ByteCell](1, size_of[ByteBuffer]())
    var plan = MemoryPlan(
        _checked_add(PreparedMemory.storage_bytes(0, 0), shape.storage_bytes()),
        backing=memory,
    )
    var pool = PreparedBytePool(
        plan.partition(shape), memory, memory, len(bytes)
    )
    var output = pool.checkout()
    output.extend(bytes)
    return output^.share(memory)


def store_key[
    D: KeyDomain
](
    key: StableKey[D], pool: PreparedBytePool, controls: PreparedMemory
) raises MemoryError -> SharedPreparedBytes:
    var output = pool.checkout()
    output.extend(key.as_bytes())
    return output^.share(controls)
