"""Typed SQL environment capabilities (`HasSqlMemory`, `HasSqlClient`, `HasSqlTokioRuntime`)."""

from effect import HasMemory, PreparedMemory, RegionAllocator
from .client import SqlClient
from .runtime import HasSqlTokioRuntime, SharedTokioRuntime


trait HasSqlMemory(HasMemory):
    """Selects the consumer's dedicated `Region[SqlSegment]` and control memory from `R`.
    """

    def sql_segment_allocator(ref self) -> ref[self] RegionAllocator:
        ...

    def sql_control_memory(ref self) -> ref[self] PreparedMemory:
        ...


trait HasSqlClient(HasMemory):
    """Selects the consumer's prepared `SqlClient` capability from `R`."""

    def sql_client(ref self) -> ref[self] SqlClient:
        ...
