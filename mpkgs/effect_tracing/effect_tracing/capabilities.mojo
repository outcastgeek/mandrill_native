"""Composable `R` capability trait for universal `Effect[A, E, R]` tracing consumers."""

from effect import HasMemory, PreparedMemory, RegionAllocator


trait HasTracingMemory(HasMemory):
    """Supplies the consumer's dedicated `Region[TracingSeg]` allocator and control storage.

    Combine this trait with `effect.HasTracer`, `effect.HasLogger`, `effect.HasClock`,
    and application capabilities on a single universal `R` bag.
    """

    def tracing_segment_allocator(ref self) -> ref[self] RegionAllocator:
        ...

    def tracing_control_memory(ref self) -> ref[self] PreparedMemory:
        ...
