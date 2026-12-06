"""Compiler layout and actual fixed control inventory for a cache producer.

The queued Mojo producer uses separate scope, provider, notice and graph
records. Its driver supplies their count and maximum compiler layout together;
the Rust five-frame representation is not a Mojo storage demand. This demand
describes fixed producer controls. Business recipes and provider storage must
also come from the selected R-backed memory capabilities; their additional
demands are not represented by this fixed control count.
"""
from ..memory.layout import MemoryLayout
from ..memory.storage import MemoryError, _checked_mul


@fieldwise_init
struct CacheLoaderDemand(ImplicitlyCopyable, Movable):
    var layout: MemoryLayout
    var cells_per_load: Int

    def cells(self, active: Int) raises MemoryError -> Int:
        if self.cells_per_load <= 0:
            raise MemoryError(MemoryError.InvalidLayout)
        return _checked_mul(active, self.cells_per_load)
