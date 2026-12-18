"""Shared typed operation rows with lexical outside-gate state custody."""
from std.sys import size_of
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..issue import SchemaIssue, SchemaIssueKind
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    Region,
    RegionKey,
    SlotPool,
    PoolLease,
    SharedSlot,
    Reservation,
)
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


struct _OperationCell[S: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var state: Optional[Self.S]
    var handles: Int

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.state = None
        self.handles = 0


@fieldwise_init
struct StateAccess[S: Movable & Deinitable, origin: ImmOrigin](Movable):
    var _cell: Pointer[_OperationCell[Self.S], MutUnsafeUntrackedOrigin]
    var _anchor: Pointer[OperationHandle[Self.S], Self.origin]
    var state: Optional[Self.S]

    def __deinit__(deinit self):
        # The borrowed handle pins the row until its exact state is restored.
        # Codecs, representations, mappers and payload drops run outside gate.
        with BlockingScopedLock(self._cell[].gate):
            self._cell[].state = self.state.take()
        _ = self._anchor


@fieldwise_init
struct OperationHandle[S: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _owner: SharedSlot[_OperationCell[Self.S]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.S]()

    @staticmethod
    def reserve_ordinary(
        memory: PreparedMemory,
    ) raises MemoryError -> Reservation[_OperationCell[Self.S]]:
        return memory.reserve[_OperationCell[Self.S]]()

    @staticmethod
    def publish_ordinary(
        var reservation: Reservation[_OperationCell[Self.S]], var state: Self.S
    ) -> Self:
        var cell = reservation^.initialize(_OperationCell[Self.S]())
        cell.value().state = state^
        cell.value().handles = 1
        return Self(cell^.share())

    @staticmethod
    def ordinary(
        var state: Self.S, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self.publish_ordinary(Self.reserve_ordinary(memory), state^)

    def try_clone(self) raises MemoryError -> Self:
        var owner = self._owner.try_clone()
        var pointer = self._owner._unsafe_mut_pointer()
        with BlockingScopedLock(pointer[].gate):
            pointer[].handles += 1
        return Self(owner^)

    def access(
        ref self,
    ) raises SchemaIssue -> StateAccess[Self.S, origin_of(self)]:
        var pointer = self._owner._unsafe_mut_pointer()
        var state: Optional[Self.S] = None
        with BlockingScopedLock(pointer[].gate):
            if pointer[].state:
                state = pointer[].state.take()
        if not state:
            raise SchemaIssue(SchemaIssueKind.invalid_definition)
        return StateAccess[Self.S, origin_of(self)](
            pointer, Pointer(to=self), state^
        )

    def __deinit__(deinit self):
        var pointer = self._owner._unsafe_mut_pointer()
        var retired: Optional[Self.S] = None
        with BlockingScopedLock(pointer[].gate):
            pointer[].handles -= 1
            if pointer[].handles == 0 and pointer[].state:
                retired = pointer[].state.take()
        _ = retired^
        _ = self._owner^


@fieldwise_init
struct OperationPool[S: Movable & Deinitable](Movable):
    var slots: SlotPool[_OperationCell[Self.S]]

    @staticmethod
    def record_bytes() -> Int:
        return size_of[_OperationCell[Self.S]]()

    @staticmethod
    def storage_bytes(operations: Int) raises MemoryError -> Int:
        if operations < 0:
            raise MemoryError(MemoryError.InvalidLayout)
        return PreparedMemory.storage_bytes(
            operations, size_of[_OperationCell[Self.S]]()
        )

    @staticmethod
    def prepare[
        Tag: AnyType
    ](var region: Region[Tag], operations: Int) raises MemoryError -> Self:
        _ = Self.storage_bytes(operations)
        if region.select(RegionKey[Tag]()).usage().capacity != operations:
            raise MemoryError(MemoryError.InvalidLayout)

        def initialize(index: Int) raises MemoryError -> _OperationCell[Self.S]:
            return _OperationCell[Self.S]()

        return Self(region^.prepare_pool[_OperationCell[Self.S]](initialize))

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.slots.try_clone())

    def reserve(self) raises MemoryError -> PoolLease[_OperationCell[Self.S]]:
        return self.slots.try_checkout()

    @staticmethod
    def publish(
        var row: PoolLease[_OperationCell[Self.S]], var state: Self.S
    ) -> OperationHandle[Self.S]:
        row.value().state = state^
        row.value().handles = 1
        return OperationHandle[Self.S](row^.share())
