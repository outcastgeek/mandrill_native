"""Explicit Effect environment capabilities (`HasIdentityMemory`, `HasIdentity`)."""

from effect import HasMemory, PreparedMemory, RegionAllocator
from .handle import IdentityHandle


trait HasIdentityMemory(HasMemory):
    """Selects consumer's dedicated `Region[IdentitySegment]` and control memory from `R`.
    """

    def identity_segment_allocator(ref self) -> ref[self] RegionAllocator:
        ...

    def identity_control_memory(ref self) -> ref[self] PreparedMemory:
        ...


trait HasIdentity(HasMemory):
    """Selects consumer's policy- and capability-typed `IdentityHandle` from `R`.
    """

    comptime IdentityCaps: UInt32
    comptime IdentityPolicies: UInt32

    def identity(
        ref self,
    ) -> ref[self] IdentityHandle[Self.IdentityCaps, Self.IdentityPolicies]:
        ...
