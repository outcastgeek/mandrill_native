"""Composable `R` capability traits for universal `Effect[A, E, R]` OpenTelemetry consumers."""

from effect import HasMemory, PreparedMemory, RegionAllocator
from .backend import HasOtel


trait HasOtelMemory(HasMemory):
    """Supplies the consumer's dedicated `Region[OtelSeg]` allocator and control storage.

    Combine this trait with `HasOtel`, `effect.HasTracer`, `effect.HasLogger`,
    `effect.HasClock`, `effect.HasMetricRecorder`, and application capabilities
    on a single universal `R` bag.
    """

    def otel_segment_allocator(ref self) -> ref[self] RegionAllocator:
        ...

    def otel_control_memory(ref self) -> ref[self] PreparedMemory:
        ...
