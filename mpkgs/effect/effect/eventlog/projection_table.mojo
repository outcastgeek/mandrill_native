"""Fixed compatibility and ordinary R-grown rows for one projection CAS gate."""
from ..memory.storage import PreparedMemory, MemoryError, _checked_add
from ..memory.buffer import PreparedValues
from ..core.capture import UnsafeAuditedCapture, require_owned_capture


def _reserve_geometric[
    T: Movable & Deinitable
](
    mut values: PreparedValues[T], memory: PreparedMemory, required: Int
) raises MemoryError:
    if required < 0:
        raise MemoryError(MemoryError.InvalidRange)
    var cap = values.capacity()
    if required <= cap:
        return
    var doubled = cap * 2 if cap <= Int.max // 2 else required
    var target = max(required, doubled)
    if target > required:
        try:
            values.reserve_capacity(memory, target)
            return
        except:
            pass
    values.reserve_capacity(memory, required)


struct _ProjectionTable[T: Movable & Deinitable, capacity: Int](
    Movable, Sized, UnsafeAuditedCapture
):
    comptime fixed_capacity = Self.capacity if Self.capacity >= 0 else 0
    var fixed: Array[Optional[Self.T], Self.fixed_capacity]
    var ordinary: PreparedValues[Optional[Self.T]]
    var memory: Optional[PreparedMemory]
    var limit: Int

    def __init__(out self):
        comptime assert (
            Self.capacity > 0
        ), "fixed projection capacity must be positive"
        self.fixed = Array[Optional[Self.T], Self.fixed_capacity]()
        self.ordinary = PreparedValues[Optional[Self.T]]()
        self.memory = None
        self.limit = Self.capacity

    def __init__(
        out self, memory: PreparedMemory, limit: Int
    ) raises MemoryError:
        comptime assert (
            Self.capacity < 0
        ), "runtime constructor selects the ordinary projection table"
        if limit <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        self.fixed = Array[Optional[Self.T], Self.fixed_capacity]()
        self.ordinary = PreparedValues[Optional[Self.T]]()
        self.memory = memory.try_clone()
        self.limit = limit

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __len__(self) -> Int:
        comptime if Self.capacity >= 0:
            return Self.capacity
        else:
            return len(self.ordinary)

    def get(ref self, index: Int) -> ref[self] Optional[Self.T]:
        # All callers hold the store gate and derive index from the row count.
        comptime if Self.capacity >= 0:
            return Pointer[Optional[Self.T], origin_of(self)](
                unsafe_from_address=Int(Pointer(to=self.fixed[index]))
            )[]
        else:
            return Pointer[Optional[Self.T], origin_of(self)](
                unsafe_from_address=Int(
                    Pointer(to=self.ordinary._unsafe_at(index))
                )
            )[]

    def vacant(self) -> Int:
        for index in range(len(self)):
            if not self.get(index):
                return index
        return -1

    def grow(mut self) raises MemoryError -> Int:
        comptime if Self.capacity >= 0:
            raise MemoryError(MemoryError.NoSlot)
        else:
            var index = len(self.ordinary)
            _reserve_geometric(
                self.ordinary, self.memory.value(), _checked_add(index, 1)
            )
            self.ordinary.append(None)
            return index
