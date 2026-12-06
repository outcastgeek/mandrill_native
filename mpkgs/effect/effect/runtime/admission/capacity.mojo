"""Explicit checked admission bounds, independent of physical storage."""
from ...memory.storage import MemoryError


struct AdmissionCapacity(ImplicitlyCopyable, Movable):
    """Either no active-work bound or one positive runtime maximum."""

    var _maximum: Optional[Int]

    def __init__(out self):
        self._maximum = None

    @staticmethod
    def unbounded() -> Self:
        return Self()

    @staticmethod
    def bounded(maximum: Int) raises MemoryError -> Self:
        if maximum <= 0:
            raise MemoryError(MemoryError.InvalidRange)
        var capacity = Self()
        capacity._maximum = maximum
        return capacity

    def maximum(self) -> Optional[Int]:
        return self._maximum.copy()

    def is_full(self, active: Int) -> Bool:
        if case .some(maximum) = self._maximum:
            return active == maximum
        return False
