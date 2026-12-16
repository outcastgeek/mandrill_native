"""Finite startup inventory of inline immutable payload cells."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ..layout import MemoryLayout
from ..storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryError,
    MemoryPlan,
    MemoryUsage,
    PreparedMemory,
    Partition,
    Region,
    SlotPool,
    _validate_alignment,
)
from .storage import _PayloadCell, _PayloadOwner
from .handles import PreparedPayloadReservation


struct _PayloadRegion[T: Movable & Deinitable]:
    pass


struct PreparedPayloadPool[T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Prepare empty cells before candidate construction or fanout admission.

    Reservation and every preclaimed link/view retain the same cell. Its final
    owner clears the initialized payload before that cell returns to this pool.
    """

    var _slots: SlotPool[_PayloadCell[Self.T]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[SlotPool[_PayloadCell[Self.T]]]()

    def __init__(out self, *, var unsafe_slots: SlotPool[_PayloadCell[Self.T]]):
        """Unsafe: every idle cell is unpublished and contains no initialized T.

        Every checkout must enter _PayloadOwner retirement before publication;
        no other alias may mutate a cell or bypass final-owner clearing.
        """
        require_owned_capture[Self.T]()
        self._slots = unsafe_slots^

    @staticmethod
    def layout() -> MemoryLayout:
        return MemoryLayout.of[_PayloadCell[Self.T]]()

    @staticmethod
    def storage_bytes(
        count: Int, alignment: Int = CACHE_LINE_ALIGNMENT
    ) raises MemoryError -> Int:
        """Complete typed pool partition geometry, including control and padding.
        """
        var layout = Self.layout()
        _validate_alignment(alignment, layout.alignment())
        return PreparedMemory.storage_bytes(count, layout.size(), alignment)

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        count: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Self:
        require_owned_capture[Self.T]()
        _ = Self.storage_bytes(count, alignment)
        var layout = Self.layout()
        var cells = plan.partition(
            Partition[_PayloadRegion[Self.T]](
                count, layout.size(), alignment=alignment
            )
        )
        return Self.prepare(cells^)

    @staticmethod
    def prepare[
        Tag: AnyType
    ](var cells: Region[Tag]) raises MemoryError -> Self:
        """Consume the caller-selected preparing region into empty payload cells.
        """
        require_owned_capture[Self.T]()

        def empty(index: Int) raises MemoryError -> _PayloadCell[Self.T]:
            return _PayloadCell[Self.T]()

        return Self(
            unsafe_slots=cells^.prepare_pool[_PayloadCell[Self.T]](empty)
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_slots=self._slots.try_clone())

    def usage(self) -> MemoryUsage:
        return self._slots.usage()

    def reserve(self) raises MemoryError -> PreparedPayloadReservation[Self.T]:
        """Admit physical cell custody before constructing its candidate value.
        """
        var slot = self._slots.try_checkout().share()
        var owner = _PayloadOwner[Self.T](unsafe_slot=slot^)
        return PreparedPayloadReservation[Self.T](unsafe_owner=owner^)
