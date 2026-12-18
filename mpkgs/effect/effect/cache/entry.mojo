"""Retained cache key and generation identities over stock slot ownership."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from .shared import Cell, CellLease
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    Reservation,
    SharedSlot,
    WeakSlot,
    _Gate,
    _record,
)


struct IndexEntry[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def __init__(out self, *, var owner: SharedSlot[Self.T]):
        self.owner = owner^

    @staticmethod
    def publish(var lease: Reservation[Self.T], var entry: Self.T) -> Self:
        return Self(owner=lease^.initialize(entry^).share())

    @staticmethod
    def publish(var lease: CellLease[Self.T], var entry: Self.T) -> Self:
        var cell = lease^.publish(entry^)
        return Self(owner=cell^.into_owner())

    def value(self) -> ref[self] Self.T:
        return self.owner.value()

    def _unsafe_mut_pointer(self) -> Pointer[Self.T, MutUnsafeUntrackedOrigin]:
        return Pointer[Self.T, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self.owner.value()))
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(owner=self.owner.try_clone())

    def same_entry(self, other: Self) -> Bool:
        return (
            self.owner._unsafe_header == other.owner._unsafe_header
            and self.owner._unsafe_index == other.owner._unsafe_index
        )

    def downgrade(self) raises MemoryError -> WeakIndexEntry[Self.T]:
        return WeakIndexEntry[Self.T](self.owner.downgrade())


@fieldwise_init
struct WeakIndexEntry[T: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var owner: WeakSlot[Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone())

    def same_entry(self, other: Self) -> Bool:
        return (
            self.owner._unsafe_header == other.owner._unsafe_header
            and self.owner._unsafe_index == other.owner._unsafe_index
            and self.owner._unsafe_generation == other.owner._unsafe_generation
        )

    def matches_entry(self, entry: IndexEntry[Self.T]) -> Bool:
        # The live strong alias prevents its physical generation from recycling.
        if (
            self.owner._unsafe_header != entry.owner._unsafe_header
            or self.owner._unsafe_index != entry.owner._unsafe_index
        ):
            return False
        return self.is_live()

    def is_live(self) -> Bool:
        var gate = _Gate(self.owner._unsafe_header)
        var record = _record(
            self.owner._unsafe_header, self.owner._unsafe_index
        )
        var live = (
            record[].generation == self.owner._unsafe_generation
            and record[].owners > 0
            and record[].initialized
            and record[].shared
        )
        _ = gate^
        return live

    def into_entry(deinit self) -> Optional[IndexEntry[Self.T]]:
        if case .some(var owner) = self.owner^.into_shared():
            return IndexEntry[Self.T](owner=owner^)
        return None

    def upgrade(self) raises MemoryError -> Optional[IndexEntry[Self.T]]:
        var upgraded = self.owner.upgrade()
        if case .some(var owner) = upgraded^:
            return IndexEntry[Self.T](owner=owner^)
        return None


struct EntryKey[K: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var owner: SharedSlot[Self.K]
    var origin: Optional[Cell[UInt8]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    def __init__(
        out self,
        *,
        var owner: SharedSlot[Self.K],
        var origin: Optional[Cell[UInt8]] = None,
    ):
        self.owner = owner^
        self.origin = origin^

    @staticmethod
    def from_prepared(var cell: Cell[Self.K], var origin: Cell[UInt8]) -> Self:
        return Self(owner=cell^.into_owner(), origin=origin^)

    @staticmethod
    def prepare(
        memory: PreparedMemory, var key: Self.K
    ) raises MemoryError -> Self:
        return Self(owner=memory.reserve[Self.K]().initialize(key^).share())

    def value(self) -> ref[self] Self.K:
        return self.owner.value()

    def try_clone(self) raises MemoryError -> Self:
        var origin: Optional[Cell[UInt8]] = None
        if self.origin:
            origin = self.origin.value().try_clone()
        return Self(owner=self.owner.try_clone(), origin=origin^)

    def into_parts(
        deinit self,
    ) -> Tuple[SharedSlot[Self.K], Optional[Cell[UInt8]]]:
        """Transfer the retained key and its origin without another retain."""
        return self.owner^, self.origin^
