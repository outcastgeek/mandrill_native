"""Ordered selected-R collections shared by ordinary and regional atom graphs."""
from .identity import AtomId, RegistryKey
from ...memory.storage import PreparedMemory, MemoryError, SlotPool, PoolLease
from ...memory.buffer import PreparedValues
from ...cache.index import CacheList
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


def insert_reserved[
    T: Movable & Deinitable
](mut values: PreparedValues[T], index: Int, var value: T) raises MemoryError:
    """Insert into admitted capacity, moving each initialized suffix once."""
    if index < 0 or index > len(values):
        raise MemoryError(MemoryError.InvalidRange)
    if len(values) == values.capacity():
        raise MemoryError(MemoryError.NoSlot)
    var pointer = values._unsafe_ptr()
    for offset in range(len(values), index, -1):
        pointer.unsafe_offset(offset).unsafe_write(
            pointer.unsafe_offset(offset - 1).unsafe_take_pointee()
        )
    pointer.unsafe_offset(index).unsafe_write(value^)
    values._unsafe_length += 1


def _insert[
    T: Movable & Deinitable
](mut values: CacheList[T], index: Int, var value: T) raises MemoryError:
    values.try_reserve_additional(1)
    if values.prepared:
        insert_reserved(values.prepared.value().value(), index, value^)
    else:
        insert_reserved(values.ordinary, index, value^)


struct OrderedSet[K: RegistryKey](Movable, Sized, UnsafeAuditedCapture):
    var _values: CacheList[Self.K]
    var _pool: Optional[SlotPool[PreparedValues[Self.K]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        self._values = CacheList[Self.K](memory)
        self._pool = None

    def __init__(
        out self, pool: SlotPool[PreparedValues[Self.K]]
    ) raises MemoryError:
        var retained = pool.try_clone()
        var lease = pool.try_checkout()
        self._values = CacheList[Self.K](loan=lease^)
        self._pool = retained^

    def __len__(self) -> Int:
        return len(self._values)

    def at(ref self, index: Int) -> ref[self] Self.K:
        return Pointer[Self.K, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self._values.get(index)))
        )[]

    def position(self, key: Self.K) -> Int:
        var low = 0
        var high = len(self)
        while low < high:
            var middle = low + (high - low) // 2
            if self.at(middle).less(key):
                low = middle + 1
            else:
                high = middle
        return low

    def contains(self, key: Self.K) -> Bool:
        var index = self.position(key)
        return index < len(self) and self.at(index).equals(key)

    def admit(mut self, key: Self.K) raises MemoryError:
        if not self.contains(key):
            self._values.try_reserve_additional(1)

    def insert(mut self, var key: Self.K) raises MemoryError -> Bool:
        var index = self.position(key)
        if index < len(self) and self.at(index).equals(key):
            return False
        _insert(self._values, index, key^)
        return True

    def remove(mut self, key: Self.K) -> Bool:
        var index = self.position(key)
        if index == len(self) or not self.at(index).equals(key):
            return False
        var removed = self._values.remove(index)
        _ = removed^
        return True

    def pop_first(mut self) -> Optional[Self.K]:
        return self._values.pop_front()

    def clear(mut self):
        self._values.clear()

    def try_clone(self) raises MemoryError -> Self:
        var result: Self
        if self._pool:
            result = Self(self._pool.value())
        else:
            result = Self(self._values.memory.value())
        for index in range(len(self)):
            _ = result.insert(self.at(index).try_clone())
        return result^


@fieldwise_init
struct MapEntry[V: Movable & Deinitable, K: RegistryKey = AtomId](
    Movable, UnsafeAuditedCapture
):
    var id: Self.K
    var value: Self.V

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.V]()

    def into_parts(deinit self) -> Tuple[Self.K, Self.V]:
        return self.id^, self.value^


struct AtomMap[V: Movable & Deinitable, K: RegistryKey = AtomId](
    Movable, Sized, UnsafeAuditedCapture
):
    var _values: CacheList[MapEntry[Self.V, Self.K]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.V]()

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        self._values = CacheList[MapEntry[Self.V, Self.K]](memory)

    def __init__(
        out self, *, var prepared: PreparedValues[MapEntry[Self.V, Self.K]]
    ):
        self._values = CacheList[MapEntry[Self.V, Self.K]]()
        self._values.ordinary = prepared^
        # A missing growth authority makes this actual typed buffer finite.

    def __len__(self) -> Int:
        return len(self._values)

    def at_index(ref self, index: Int) -> ref[self] Self.V:
        return Pointer[Self.V, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self._values.get(index).value))
        )[]

    def key_at(ref self, index: Int) -> ref[self] Self.K:
        return Pointer[Self.K, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self._values.get(index).id))
        )[]

    def position(self, key: Self.K) -> Int:
        var low = 0
        var high = len(self)
        while low < high:
            var middle = low + (high - low) // 2
            if self.key_at(middle).less(key):
                low = middle + 1
            else:
                high = middle
        return low

    def find(self, key: Self.K) -> Int:
        var index = self.position(key)
        if index < len(self) and self.key_at(index).equals(key):
            return index
        return -1

    def admit(mut self, key: Self.K) raises MemoryError:
        if self.find(key) < 0:
            self._values.try_reserve_additional(1)

    def insert(
        mut self, var key: Self.K, var value: Self.V
    ) raises MemoryError -> Optional[Self.V]:
        var index = self.position(key)
        if index < len(self) and self.key_at(index).equals(key):
            var pointer = Pointer[Self.V, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(Pointer(to=self.at_index(index)))
            )
            var previous = pointer.unsafe_take_pointee()
            pointer.unsafe_write(value^)
            return previous^
        _insert(self._values, index, MapEntry[Self.V, Self.K](key^, value^))
        return None

    def remove(mut self, key: Self.K) -> Optional[Self.V]:
        var index = self.find(key)
        if index < 0:
            return None
        var entry = self._values.remove(index)
        var id, value = entry.take().into_parts()
        _ = id^
        return value^

    def clear(mut self):
        self._values.clear()


comptime Map[K: RegistryKey, V: Movable & Deinitable] = AtomMap[V, K]
comptime AtomSet = OrderedSet[AtomId]
comptime Set[K: RegistryKey] = OrderedSet[K]
