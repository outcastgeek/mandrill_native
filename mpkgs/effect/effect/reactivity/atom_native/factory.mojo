"""Owned native Atom body factories with invocation-scoped coroutine borrows.

The from_body capture boundary must require_owned_capture for the concrete
factory. Each invocation receives its own native Atom context, which owns the
graph-future context and shared dependency tracking without owning or borrowing
R. Bound Effects run against R only through the canonical parent graph driver.
"""
from std.builtin._coroutine import Coroutine
from .context import NativeAtomProgramContext
from ...core.computation import Exit, HasMemory
from ...memory.storage import MemoryError
from ...runtime.native_context import FutureContext


trait NativeAtomBodyFactory(Deinitable, Movable):
    """Typed async body producing a complete owned Atom evaluation outcome."""

    comptime Value: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Environment: HasMemory

    def make(
        ref self,
        ref context: NativeAtomProgramContext[Self.Error, Self.Environment],
        mut native: FutureContext,
    ) raises MemoryError -> Coroutine[
        Exit[Self.Value, Self.Error],
        origin_of(self, context, native)._mlir_origin,
    ]:
        """Retain exact factory/context borrows through native completion.

        Native bodies may await the context's tracked bind and cooperate
        operations. No environment reference or replacement R enters this
        protocol; the context submits work to the existing parent driver.
        """
        ...
