"""Typed hydration directions used by ordinary and prepared mutation graphs."""
from .types import HydrationError, PreparedHydrationError
from ..atom_ref.errors import AtomRefError
from ..registry.identity import AtomId
from ...persistence.types import StoreRevision
from ...memory.storage import MemoryError

from .types import HydrationRuntimeError


trait HydrationDescription(Deinitable, Movable):
    comptime A: Movable & Deinitable
    comptime Encoded: Movable & Deinitable
    comptime Error: HydrationRuntimeError

    def try_clone(self) raises MemoryError -> Self:
        ...

    def atom(ref self) -> ref[self] AtomId:
        ...

    def encode(
        self, value: Self.A, revision: StoreRevision
    ) raises Self.Error -> Self.Encoded:
        ...

    def decode(
        self, bytes: Span[mut=False, UInt8, _]
    ) raises Self.Error -> Tuple[Self.A, StoreRevision]:
        ...
