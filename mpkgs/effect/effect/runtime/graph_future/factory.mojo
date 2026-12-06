"""Native body factories whose Effect requests are polled by the parent driver.

Only the private canonical graph-future adapter dispatches make_graph. It
prepares a fresh GraphFutureContext and pins the concrete GraphInvocation for
every invocation, retaining both and native completion owners until settlement. The
body receives no R borrow: only the parent driver polls its requests against
that driver's original mutable environment.
"""
from std.builtin._coroutine import Coroutine
from ..native_context import FutureFactory, FutureContext
from .context import GraphFutureContext
from ...memory.storage import MemoryError
from ...memory.layout import MemoryLayout
from ...scope.shared import SharedScope


trait GraphFutureFactory(FutureFactory):
    """Origin-carrying native body plus an owning evaluation-scope selector."""

    comptime GraphError: Movable & Deinitable
    comptime GraphInvocation: Movable & Deinitable

    @staticmethod
    def graph_context_layout() -> MemoryLayout:
        """Compiler layout for this factory's actual lane and context roles."""
        return (
            GraphFutureContext[Self.GraphError, Self.Environment]
            .invocation_layout()
            .maximum(MemoryLayout.of[Self.GraphInvocation]())
        )

    @staticmethod
    def graph_binding_layout[A: Movable & Deinitable]() -> MemoryLayout:
        """Include the typed A/Error/R request without imposing a capacity."""
        return GraphFutureContext[
            Self.GraphError, Self.Environment
        ].binding_layout[A]()

    def graph_scope(self) raises MemoryError -> SharedScope[Self.GraphError]:
        """Retain the scope used by this invocation's bound resources."""
        ...

    def prepare_graph(
        self,
        graph: GraphFutureContext[Self.GraphError, Self.Environment],
    ) raises MemoryError -> Self.GraphInvocation:
        """Produce this invocation's owned state before native execution.

        The canonical adapter reserves and pins the returned concrete record in
        selected R storage before make_graph borrows it. No coroutine is made
        here, and this preparation does not borrow the application environment.
        """
        ...

    def make_graph(
        ref self,
        ref invocation: Self.GraphInvocation,
        mut native: FutureContext,
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, invocation, native)._mlir_origin
    ]:
        """Borrow the stable factory and its pinned invocation directly.

        The adapter retains both through actual native completion. The body
        receives no R borrow; only the parent driver polls bound Effects.
        """
        ...

    def make(
        ref self,
        ref environment: Self.Environment,
        mut native: FutureContext,
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, environment, native)._mlir_origin
    ]:
        """Reject the ordinary factory route without casting an R borrow."""
        raise MemoryError(MemoryError.UnsupportedRunContract)
