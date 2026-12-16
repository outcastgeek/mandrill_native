"""Native Atom bodies dispatch through the canonical scoped graph driver."""
from std.builtin._coroutine import Coroutine
from .factory import NativeAtomBodyFactory
from .context import NativeAtomProgramContext
from ..atom_program import AtomProgram
from ..atom_ref.context import AtomReadContext
from ...core.computation import Effect, EffectConstruction, Exit
from ...core.outcome import FailureReason
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError, SharedSlot
from ...runtime.native_context import FutureContext
from ...runtime.graph_future.context import GraphFutureContext
from ...runtime.graph_future.factory import GraphFutureFactory
from ...scope.shared import SharedScope
from ...scope.execution import PreparedScopedExecution
from ...scope.scoped import scoped_with_storage


@fieldwise_init
struct _AtomFutureFactory[F: NativeAtomBodyFactory](
    GraphFutureFactory, UnsafeAuditedCapture
):
    comptime Value = Exit[Self.F.Value, Self.F.Error]
    comptime GraphError = Self.F.Error
    comptime Environment = Self.F.Environment
    comptime GraphInvocation = NativeAtomProgramContext[
        Self.GraphError, Self.Environment
    ]
    var factory: SharedSlot[Self.F]
    var tracking: AtomReadContext
    var scope: SharedScope[Self.F.Error]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()

    def graph_scope(self) raises MemoryError -> SharedScope[Self.GraphError]:
        return self.scope.try_clone()

    def make(
        ref self, ref environment: Self.Environment, mut native: FutureContext
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, environment, native)._mlir_origin
    ]:
        # Only the graph-aware native dispatcher may invoke this adapter.
        raise MemoryError(MemoryError.UnsupportedRunContract)

    def prepare_graph(
        self, graph: GraphFutureContext[Self.GraphError, Self.Environment]
    ) raises MemoryError -> Self.GraphInvocation:
        return Self.GraphInvocation(
            graph.try_clone(), self.tracking.try_clone()
        )

    def make_graph(
        ref self,
        ref invocation: Self.GraphInvocation,
        mut native: FutureContext,
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, invocation, native)._mlir_origin
    ]:
        # The native operation pins invocation through the actual frame join.
        return self.factory.value().make(invocation, native)


@fieldwise_init
struct _BodyRun[F: NativeAtomBodyFactory](Movable, UnsafeAuditedCapture):
    var factory: SharedSlot[Self.F]
    var tracking: AtomReadContext
    var construction: EffectConstruction[Self.F.Error, Self.F.Environment]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()


def _make_body[
    F: NativeAtomBodyFactory
](
    capture: _BodyRun[F],
    scope: SharedScope[F.Error],
    mut environment: F.Environment,
) raises FailureReason[F.Error] -> Effect[F.Value, F.Error, F.Environment]:
    try:
        var factory = _AtomFutureFactory[F](
            capture.factory.try_clone(),
            capture.tracking.try_clone(),
            scope.try_clone(),
        )
        return Effect[
            F.Value, F.Error, F.Environment
        ].from_exit_future_with_context_with_storage(
            capture.construction, factory^
        )
    except error:
        raise FailureReason[F.Error].expected(
            capture.construction.capacity_error(error)
        )


@fieldwise_init
struct _Body[F: NativeAtomBodyFactory](
    Movable,
    def(
        EffectConstruction[F.Error, F.Environment], var AtomReadContext
    ) -> Effect[F.Value, F.Error, F.Environment],
):
    var factory: SharedSlot[Self.F]
    var execution: PreparedScopedExecution[Self.F.Error]

    def __call__(
        self,
        construction: EffectConstruction[Self.F.Error, Self.F.Environment],
        var tracking: AtomReadContext,
    ) -> Effect[Self.F.Value, Self.F.Error, Self.F.Environment]:
        try:
            var run = _BodyRun[Self.F](
                self.factory.try_clone(), tracking^, construction.try_clone()
            )
            return scoped_with_storage[
                _BodyRun[Self.F],
                Self.F.Value,
                Self.F.Error,
                Self.F.Environment,
                _make_body[Self.F],
            ](construction, run^, 0, self.execution.try_clone())
        except error:
            return .construction_refused(construction, error^)


def native_from_body[
    F: NativeAtomBodyFactory
](
    construction: EffectConstruction[F.Error, F.Environment],
    execution: PreparedScopedExecution[F.Error],
    var factory: F,
) -> AtomProgram[F.Value, F.Error, F.Environment]:
    require_owned_capture[F]()
    try:
        var body = construction.capture(factory^)
        var scoped = execution.try_clone()
        return AtomProgram[F.Value, F.Error, F.Environment].with_recipe(
            construction, _Body[F](body^, scoped^)
        )
    except error:
        return AtomProgram[F.Value, F.Error, F.Environment].refused(
            construction, error
        )
