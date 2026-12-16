"""Shared cache payload ownership backed by the selected R slot inventory."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryError,
    Reservation,
    SharedSlot,
    WeakSlot,
    HasMemory,
    _record,
    _validate_alignment,
)
from ..memory.layout import MemoryLayout
from std.sys import size_of
from std.utils.lock import BlockingSpinLock, BlockingScopedLock


@fieldwise_init
struct _SharedValueCell[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var payload: Self.T

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def take(deinit self) -> Self.T:
        return self.payload^


struct SharedValue[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _owner: SharedSlot[_SharedValueCell[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(out self, *, var owner: SharedSlot[_SharedValueCell[Self.T]]):
        require_owned_capture[Self.T]()
        self._owner = owner^

    @staticmethod
    def prepare(
        memory: PreparedMemory, var value: Self.T
    ) raises MemoryError -> Self:
        var reservation = PreparedSharedValueReservation[Self.T](memory)
        return reservation^.publish(value^)

    @staticmethod
    def prepared_storage_bytes(
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Int:
        return PreparedSharedValuePool[Self.T].storage_bytes(1, alignment)

    @staticmethod
    def prepare_region(
        memory: PreparedMemory, var value: Self.T
    ) raises MemoryError -> Self:
        return Self.prepare(memory, value^)

    @staticmethod
    def reserve_with_construction[
        Storage: HasMemory
    ](storage: Storage) raises MemoryError -> PreparedSharedValueReservation[
        Self.T
    ]:
        """Admit the selected construction cell before producing its payload."""
        return PreparedSharedValueReservation[Self.T](storage.memory())

    def try_clone(self) raises MemoryError -> Self:
        return Self(owner=self._owner.try_clone())

    @staticmethod
    def layout() -> MemoryLayout:
        return MemoryLayout.of[_SharedValueCell[Self.T]]()

    def with_value[
        B: Movable & Deinitable, Inspect: def(Self.T) -> B
    ](self, inspect: Inspect) -> B:
        var pointer = self._owner._unsafe_mut_pointer()
        var gate = BlockingScopedLock(pointer[].gate)
        var result = inspect(pointer[].payload)
        _ = gate^
        _ = self._owner
        return result^

    def try_into_owned(deinit self) -> Tuple[Optional[Self.T], Optional[Self]]:
        var value, retained = self._owner^.try_unwrap()
        if case .some(var owner) = retained^:
            return None, Optional(Self(owner=owner^))
        return Optional(value.take().take()), None

    def downgrade(self) raises MemoryError -> WeakValue[Self.T]:
        return WeakValue[Self.T](owner=self._owner.downgrade())

    def same_value(self, other: Self) -> Bool:
        return (
            self._owner._unsafe_header == other._owner._unsafe_header
            and self._owner._unsafe_index == other._owner._unsafe_index
        )


@fieldwise_init
struct WeakValue[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var owner: WeakSlot[_SharedValueCell[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone())

    def upgrade(self) raises MemoryError -> Optional[SharedValue[Self.T]]:
        var retained = self.owner.upgrade()
        if case .some(var owner) = retained^:
            return SharedValue[Self.T](owner=owner^)
        return None


struct PreparedSharedValueReservation[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _reservation: Reservation[_SharedValueCell[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        require_owned_capture[Self.T]()
        if memory._unsafe_header[].persistent:
            raise MemoryError(MemoryError.InvalidLayout)
        self._reservation = memory.reserve[_SharedValueCell[Self.T]]()

    def publish(deinit self, var value: Self.T) -> SharedValue[Self.T]:
        return SharedValue[Self.T](
            owner=self._reservation
            ^.initialize(
                _SharedValueCell[Self.T](BlockingSpinLock(), value^)
            ).share()
        )


struct PreparedSharedValuePool[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Typed admission over existing bounded memory, with no second backing block.
    """

    var _memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        require_owned_capture[Self.T]()
        if memory._unsafe_header[].persistent:
            raise MemoryError(MemoryError.InvalidLayout)
        memory._validate_slot_layout[_SharedValueCell[Self.T]]()
        self._memory = memory.try_clone()

    @staticmethod
    def layout() -> MemoryLayout:
        return SharedValue[Self.T].layout()

    @staticmethod
    def storage_bytes(
        capacity: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        _validate_alignment(alignment, Self.layout().alignment())
        return PreparedMemory.storage_bytes(
            capacity,
            Self.layout().size(),
            alignment,
        )

    def reserve(
        self,
    ) raises MemoryError -> PreparedSharedValueReservation[Self.T]:
        return PreparedSharedValueReservation[Self.T](self._memory)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._memory)

    def close(self):
        self._memory.close()


@fieldwise_init
struct Cell[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """One initialized immutable cache generation; aliases never copy T."""

    var _owner: SharedSlot[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def value(self) -> ref[self._owner] Self.T:
        return self._owner.value()

    def into_owner(deinit self) -> SharedSlot[Self.T]:
        """Transfer this initialized generation without another ownership retain.
        """
        return self._owner^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def same_cell(self, other: Self) -> Bool:
        return (
            self._owner._unsafe_header == other._owner._unsafe_header
            and self._owner._unsafe_index == other._owner._unsafe_index
        )

    def downgrade(self) raises MemoryError -> WeakSlot[Self.T]:
        return self._owner.downgrade()

    def matches_weak(self, other: WeakSlot[Self.T]) -> Bool:
        return (
            self._owner._unsafe_header == other._unsafe_header
            and self._owner._unsafe_index == other._unsafe_index
            and _record(
                self._owner._unsafe_header, self._owner._unsafe_index
            )[].generation
            == other._unsafe_generation
        )

    def try_into_inner(deinit self) -> Tuple[Optional[Self.T], Optional[Self]]:
        var value, retained = self._owner^.try_unwrap()
        if case .some(var owner) = retained^:
            return None, Optional(Self(owner^))
        return value^, None


@fieldwise_init
struct CellLease[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _reservation: Reservation[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def publish(deinit self, var value: Self.T) -> Cell[Self.T]:
        return Cell[Self.T](self._reservation^.initialize(value^).share())


struct CellPool[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        require_owned_capture[Self.T]()
        if memory._unsafe_header[].persistent:
            raise MemoryError(MemoryError.InvalidLayout)
        memory._validate_slot_layout[Self.T]()
        self._memory = memory.try_clone()

    @staticmethod
    def layout() -> MemoryLayout:
        return MemoryLayout.of[Self.T]()

    @staticmethod
    def storage_bytes(
        capacity: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        _validate_alignment(alignment, Self.layout().alignment())
        return PreparedMemory.storage_bytes(
            capacity,
            size_of[Self.T](),
            alignment,
        )

    def reserve(self) raises MemoryError -> CellLease[Self.T]:
        return CellLease[Self.T](self._memory.reserve[Self.T]())

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._memory)

    def close(self):
        self._memory.close()
