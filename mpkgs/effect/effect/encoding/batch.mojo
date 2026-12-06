"""Physically admitted finite owned result batches shared by codec families."""
from ..memory.storage import PreparedMemory, SlotLease, MemoryError
from .result_sink import AppendableResults


struct PreparedBatch[T: Movable & Deinitable, capacity: Int](
    AppendableResults, Movable, Sized
):
    comptime Item = Self.T
    var _slot: SlotLease[Array[Optional[Self.T], Self.capacity]]
    var _used: Int

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        comptime assert Self.capacity >= 0, "batch capacity must be nonnegative"
        self._slot = memory.reserve[
            Array[Optional[Self.T], Self.capacity]
        ]().initialize(
            Array[Optional[Self.T], Self.capacity](
                fill_with=lambda (index: Int) -> Optional[Self.T]: None
            )
        )
        self._used = 0

    def __len__(self) -> Int:
        return min(max(self._used, 0), Self.capacity)

    def append(mut self, var value: Self.T) raises MemoryError:
        var index = len(self)
        if index == Self.capacity:
            raise MemoryError(MemoryError.NoSlot, index + 1, Self.capacity)
        self._slot.value()[index] = value^
        self._used = index + 1

    def take(mut self, index: Int) raises MemoryError -> Self.T:
        if index < 0 or index >= len(self) or not self._slot.value()[index]:
            raise MemoryError(MemoryError.InvalidRange, index, len(self))
        return self._slot.value()[index].take()

    def with_item[
        B: Movable, F: def(Self.T) -> B
    ](self, index: Int, inspect: F,) raises MemoryError -> B:
        if index < 0 or index >= len(self):
            raise MemoryError(MemoryError.InvalidRange, index, len(self))
        guard case .some(ref value) = self._slot.value()[index] else:
            raise MemoryError(MemoryError.InvalidRange, index, len(self))
        return inspect(value)
