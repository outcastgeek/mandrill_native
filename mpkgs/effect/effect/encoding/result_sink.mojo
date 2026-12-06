"""Move-only initialized result collections used by framing machines."""
from ..memory.storage import MemoryError


trait AppendableResults(Deinitable, Movable):
    comptime Item: Movable & Deinitable

    def append(mut self, var value: Self.Item) raises MemoryError:
        ...
