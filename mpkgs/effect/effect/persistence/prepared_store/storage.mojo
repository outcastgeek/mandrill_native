"""Startup provisions separate record, key, value and ordered-batch regions."""
from std.sys import size_of, align_of
from std.utils.lock import BlockingSpinLock
from .types import (
    PreparedStoreCapacity,
    PreparedBatchReadItem,
    PreparedStoreEntry,
    _Bytes,
)
from ...encoding.bytes import ByteBuffer
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    PreparedMemory,
    MemoryError,
    Partition,
    RegionKey,
    PoolLease,
    SlotPool,
    _checked_add,
    _aligned,
)
from ...memory.buffer import PreparedValues
from ...cache.index import _row_bytes, _prepare_rows


@fieldwise_init
struct _Record(Movable):
    var key: _Bytes
    var entry: PreparedStoreEntry

    def into_parts(deinit self) -> Tuple[_Bytes, PreparedStoreEntry]:
        return self.key^, self.entry^


@fieldwise_init
struct _State(Movable):
    var gate: BlockingSpinLock
    var revision: UInt64
    var rows: PoolLease[PreparedValues[_Record]]


struct _Rows:
    pass


struct _Owner:
    pass


struct _KeyData:
    pass


struct _KeyCells:
    pass


struct _ValueData:
    pass


struct _ValueCells:
    pass


struct _Batches:
    pass


def storage_bytes(capacity: PreparedStoreCapacity) raises MemoryError -> Int:
    capacity.validate()
    var total = PreparedMemory.storage_bytes(0, 0)
    total = _checked_add(
        _aligned(total, CACHE_LINE_ALIGNMENT),
        _row_bytes[_Record](1, capacity.entries),
    )
    total = _checked_add(
        _aligned(total, CACHE_LINE_ALIGNMENT),
        PreparedMemory.storage_bytes(
            1, size_of[_State](), max(CACHE_LINE_ALIGNMENT, align_of[_State]())
        ),
    )
    total = _checked_add(
        _aligned(total, CACHE_LINE_ALIGNMENT),
        PreparedMemory.storage_bytes(capacity.key_slots, capacity.key_bytes),
    )
    total = _checked_add(
        _aligned(total, CACHE_LINE_ALIGNMENT),
        PreparedMemory.storage_bytes(capacity.key_slots, size_of[ByteBuffer]()),
    )
    total = _checked_add(
        _aligned(total, CACHE_LINE_ALIGNMENT),
        PreparedMemory.storage_bytes(
            capacity.value_slots, capacity.value_bytes
        ),
    )
    total = _checked_add(
        _aligned(total, CACHE_LINE_ALIGNMENT),
        PreparedMemory.storage_bytes(
            capacity.value_slots, size_of[ByteBuffer]()
        ),
    )
    return _checked_add(
        _aligned(total, CACHE_LINE_ALIGNMENT),
        _row_bytes[PreparedBatchReadItem](
            capacity.batches, capacity.keys_per_batch
        ),
    )


def byte_pool[
    Data: AnyType, Cells: AnyType
](plan: MemoryPlan, count: Int, width: Int) raises MemoryError -> SlotPool[
    ByteBuffer
]:
    var data = plan.partition(Partition[Data](count, width))
    var backing = data.select(RegionKey[Data]()).try_clone()

    def initialize(
        index: Int,
    ) raises MemoryError {backing, width} -> ByteBuffer:
        return ByteBuffer(backing.allocate_bytes(width))

    return plan.partition(
        Partition[Cells](count, size_of[ByteBuffer]())
    )^.prepare_pool[ByteBuffer](initialize)


def copy_bytes(
    pool: SlotPool[ByteBuffer], input: Span[mut=False, UInt8, _]
) raises MemoryError -> _Bytes:
    var output = pool.try_checkout()
    output.value().clear()
    output.value().extend(input)
    return _Bytes(output^.share())
