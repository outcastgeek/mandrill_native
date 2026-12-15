"""Checked demand for one payload in a fresh Mojo fixed-cell region."""
from .layout import MemoryLayout
from .storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryError,
    _aligned,
    _checked_mul,
)


struct RegionAllocationDemand(ImplicitlyCopyable, Movable):
    """Actual cell strides and complete region storage, without Rust prefixes.

    Zero payload needs no occupied cells. Its standalone storage charge still
    includes the region header and alignment padding through storage_bytes().
    """

    var _cells: Int
    var _charged: Int
    var _storage: Int
    var _payload: Int
    var _alignment: Int

    def __init__(
        out self,
        layout: MemoryLayout,
        slot_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError:
        # The storage helper validates the selected region's supported alignment
        # and cell size using the same header geometry as actual preparation.
        _ = PreparedMemory.storage_bytes(0, slot_bytes, alignment)
        var requested_alignment = layout.alignment()
        if (
            layout.size() < 0
            or requested_alignment < 1
            or requested_alignment & (requested_alignment - 1) != 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        if requested_alignment > alignment:
            raise MemoryError(
                MemoryError.UnsupportedAlignment, requested_alignment, alignment
            )
        var stride = _aligned(slot_bytes, alignment)
        if stride == 0:
            stride = alignment
        # Match allocation's division-based ceiling without size+stride overflow.
        var cells = layout.size() // stride + Int(layout.size() % stride != 0)
        self._cells = cells
        self._charged = _checked_mul(cells, stride)
        self._storage = PreparedMemory.storage_bytes(
            cells, slot_bytes, alignment
        )
        self._payload = layout.size()
        self._alignment = alignment

    @staticmethod
    def for_layout(
        layout: MemoryLayout,
        slot_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Self:
        """Derive fresh-region demand; fragmented existing space may refuse."""
        return Self(layout, slot_bytes, alignment)

    def cells(self) -> Int:
        return self._cells

    def charged_bytes(self) -> Int:
        """Occupied cells times actual aligned cell stride, excluding metadata.
        """
        return self._charged

    def storage_bytes(self) -> Int:
        """Standalone Header, per-cell Records, padding, and payload strides."""
        return self._storage

    def payload_bytes(self) -> Int:
        return self._payload

    def alignment(self) -> Int:
        """Return selected region alignment, which covers payload alignment."""
        return self._alignment
