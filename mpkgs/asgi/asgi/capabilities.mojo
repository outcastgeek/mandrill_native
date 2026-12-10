"""Composable R capability traits for universal Effect[A, E, R] ASGI programs.

`R` is a composable bag of requirements (never 1:1 with memory): consumers combine
these traits with `mpkgs/effect` traits (`HasMemory`, `HasCancellation`, `HasScope`,
`HasMAXCPUProvider`, etc.) and their own domain services on a single universal `R`.
"""

from effect import (
    HasMemory,
    MemoryError,
    PreparedMemory,
    RegionAllocator,
    RunCancellation,
)
from effect.core.capture import UnsafeAuditedCapture
from .types import AsgiConnection


trait HasAsgiHostMemory(HasMemory):
    """Supplies the consumer's dedicated Rust+Tokio+Effect and ASGI driver segments.
    """

    def asgi_driver_memory(ref self) -> ref[self] PreparedMemory:
        ...

    def asgi_cleanup_memory(ref self) -> ref[self] PreparedMemory:
        ...

    def rust_server_allocator(ref self) -> ref[self] RegionAllocator:
        ...


trait HasAsgiPayloadMemory(HasMemory):
    """Supplies the consumer's dedicated zero-copy outbound payload segment."""

    def asgi_payload_allocator(ref self) -> ref[self] RegionAllocator:
        ...


trait HasAsgiRequest(HasMemory):
    """Accesses the bound per-invocation ASGI connection inside `R`."""

    def asgi_connection(self) -> Optional[AsgiConnection]:
        ...


trait HasAsgiRequestBinding(HasMemory):
    """Projects an independently owned per-invocation `R` from immutable host services.

    Preserves a single universal `R` across `AsgiServer[E, R]`, `with_host`, `run`,
    lifespan, and every concurrent Tokio request worker without data races on `mut R`.
    """

    comptime SharedServices: Movable & Deinitable & UnsafeAuditedCapture

    def snapshot_host_services(self) raises MemoryError -> Self.SharedServices:
        ...

    @staticmethod
    def bind_request(
        services: Self.SharedServices,
        var connection: AsgiConnection,
        var cancel: RunCancellation,
    ) raises MemoryError -> Self:
        ...
