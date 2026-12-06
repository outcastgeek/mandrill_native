"""Physical writer, identity and codec-checkpoint inventories in selected R storage."""
from .writer_state import (
    _WriterStorage,
    _BoundaryStorage,
    _Container,
    _NameSpan,
    _TreeFrame,
    JsonWriterPolicy,
)
from ..memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    RegionKey,
    MemoryError,
    SlotPool,
    PoolLease,
    SharedSlot,
    _checked_add,
    _checked_mul,
)
from ..memory.buffer import PreparedValues
from std.sys import size_of
from ..encoding.bytes import (
    PreparedBytePool,
    ByteBuffer,
    _Inventory as _ByteInventory,
)


struct _WriterRecords:
    pass


struct _WriterTokens:
    pass


struct _WriterSnapshots:
    pass


struct _WriterBacking:
    pass


struct _WriterControls:
    pass


struct _WriterStaging:
    pass


struct _WriterStagingBytes:
    pass


struct _WriterStagingControls:
    pass


@fieldwise_init
struct PreparedJsonWriterCapacity(ImplicitlyCopyable):
    var writers: Int
    var output_bytes: Int
    var name_bytes: Int
    var names: Int
    var depth: Int
    var tree_frames: Int
    var boundaries: Int

    def _width(self) raises MemoryError -> Int:
        if (
            self.writers < 0
            or self.output_bytes < 0
            or self.name_bytes < 0
            or self.names < 0
            or self.depth < 0
            or self.tree_frames < 0
            or self.boundaries < 0
        ):
            raise MemoryError(MemoryError.InvalidRange)
        return max(
            1,
            self.output_bytes,
            self.name_bytes,
            _checked_mul(self.names, size_of[_NameSpan]()),
            _checked_mul(self.depth, size_of[_Container]()),
            _checked_mul(self.tree_frames, size_of[_TreeFrame]()),
        )

    def _backing_count(self) raises MemoryError -> Int:
        return _checked_add(_checked_mul(self.writers, 5), self.boundaries)

    def storage_bytes(self) raises MemoryError -> Int:
        var width = self._width()
        var total = PreparedMemory.storage_bytes(
            self.writers, size_of[_WriterStorage]()
        )
        total = _checked_add(
            total, PreparedMemory.storage_bytes(self.writers, size_of[UInt8]())
        )
        total = _checked_add(
            total,
            PreparedMemory.storage_bytes(
                self.boundaries, size_of[_BoundaryStorage]()
            ),
        )
        total = _checked_add(
            total, PreparedMemory.storage_bytes(self._backing_count(), width)
        )
        total = _checked_add(
            total, PreparedMemory.storage_bytes(1, size_of[_WriterInventory]())
        )
        # Existing Mojo tree/scalar/export adapters use a separately bounded
        # byte staging bank; its actual records, backing and control are counted.
        return _checked_add(
            total,
            PreparedBytePool.storage_bytes(self.writers, self.output_bytes),
        )


struct _WriterInventory(Movable):
    var storage: SlotPool[_WriterStorage]
    var tokens: SlotPool[UInt8]
    var snapshots: SlotPool[_BoundaryStorage]
    var frames: PreparedMemory

    def __init__(
        out self,
        var storage: SlotPool[_WriterStorage],
        var tokens: SlotPool[UInt8],
        var snapshots: SlotPool[_BoundaryStorage],
        var frames: PreparedMemory,
    ):
        self.storage = storage^
        self.tokens = tokens^
        self.snapshots = snapshots^
        self.frames = frames^

    def __deinit__(deinit self):
        self.storage.close()
        self.tokens.close()
        self.snapshots.close()


@fieldwise_init
struct _WriterLease(Movable):
    var slot: PoolLease[_WriterStorage]

    def __deinit__(deinit self):
        self.slot.value().reset()
        _ = self.slot^


def prepare_inventory(
    plan: MemoryPlan,
    capacity: PreparedJsonWriterCapacity,
    frames: PreparedMemory,
) raises MemoryError -> SharedSlot[_WriterInventory]:
    _ = capacity.storage_bytes()
    var records = plan.partition(
        Partition[_WriterRecords](capacity.writers, size_of[_WriterStorage]())
    )
    var tokens = plan.partition(
        Partition[_WriterTokens](capacity.writers, size_of[UInt8]())
    )
    var snapshots = plan.partition(
        Partition[_WriterSnapshots](
            capacity.boundaries, size_of[_BoundaryStorage]()
        )
    )
    var backing = plan.partition(
        Partition[_WriterBacking](capacity._backing_count(), capacity._width())
    )
    var controls = plan.partition(
        Partition[_WriterControls](1, size_of[_WriterInventory]())
    )
    var selected = backing.select(RegionKey[_WriterBacking]()).try_clone()

    def make_storage(
        index: Int,
    ) raises MemoryError {selected, capacity} -> _WriterStorage:
        return _WriterStorage(
            selected,
            capacity.output_bytes,
            capacity.name_bytes,
            capacity.names,
            capacity.depth,
            capacity.tree_frames,
        )

    def make_token(index: Int) raises MemoryError -> UInt8:
        return 0

    def make_snapshot(
        index: Int,
    ) raises MemoryError {selected, capacity} -> _BoundaryStorage:
        return _BoundaryStorage(
            PreparedValues[_Container](selected, capacity.depth)
        )

    return (
        controls.select(RegionKey[_WriterControls]())
        .reserve[_WriterInventory]()
        .initialize(
            _WriterInventory(
                records^.prepare_pool[_WriterStorage](make_storage),
                tokens^.prepare_pool[UInt8](make_token),
                snapshots^.prepare_pool[_BoundaryStorage](make_snapshot),
                frames.try_clone(),
            )
        )
        .share()
    )


def prepare_staging(
    plan: MemoryPlan, capacity: PreparedJsonWriterCapacity
) raises MemoryError -> PreparedBytePool:
    var records = plan.partition(
        Partition[_WriterStaging](capacity.writers, size_of[ByteBuffer]())
    )
    var backing = plan.partition(
        Partition[_WriterStagingBytes](capacity.writers, capacity.output_bytes)
    )
    var controls = plan.partition(
        Partition[_WriterStagingControls](1, size_of[_ByteInventory]())
    )
    return PreparedBytePool(
        records^,
        backing.select(RegionKey[_WriterStagingBytes]()),
        controls.select(RegionKey[_WriterStagingControls]()),
        capacity.output_bytes,
    )
