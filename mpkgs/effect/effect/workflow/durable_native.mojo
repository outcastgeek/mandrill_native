"""Restricted native Durable bodies reuse the canonical pinned graph adapter."""
from std.builtin._coroutine import Coroutine
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .durable import Durable, DurableContext
from ..core.computation import Effect, EffectConstruction, Exit, HasMemory
from ..core.outcome import FailureReason, Defect, LibraryDefect
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import MemoryError, SharedSlot
from ..runtime.native_context import FutureContext
from ..runtime.graph_future.context import GraphFutureContext
from ..runtime.graph_future.factory import GraphFutureFactory
from ..scope.shared import SharedScope
from ..scope.execution import PreparedScopedExecution
from ..scope.scoped import scoped_with_storage


trait _BodyRoles(Deinitable, Movable):
    comptime Value: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Environment: HasMemory


trait NativeDurableBodyFactory(_BodyRoles):
    def make(
        ref self,
        ref context: DurableContext[Self.Error, Self.Environment],
        mut native: FutureContext,
    ) raises MemoryError -> Coroutine[
        Exit[Self.Value, Self.Error],
        origin_of(self, context, native)._mlir_origin,
    ]:
        ...


trait NativeDurableOnceBodyFactory(_BodyRoles):
    def make_once(
        deinit self,
        ref context: DurableContext[Self.Error, Self.Environment],
        mut native: FutureContext,
    ) raises MemoryError -> Coroutine[
        Exit[Self.Value, Self.Error], origin_of(context, native)._mlir_origin
    ]:
        """Transfer affine captures into the actual native body, never a borrow of self.
        """
        ...


@fieldwise_init
struct _BodyCell[F: _BodyRoles](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var factory: Optional[Self.F]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()


__async def _consumed[
    A: Movable & Deinitable, E: Movable & Deinitable
]() -> Exit[A, E]:
    return .failure(
        FailureReason[E].defected(
            Defect.library(LibraryDefect.WorkflowConsumed)
        )
    )


@fieldwise_init
struct _DurableFuture[F: _BodyRoles, once: Bool](
    GraphFutureFactory, UnsafeAuditedCapture
):
    comptime Value = Exit[Self.F.Value, Self.F.Error]
    comptime GraphError = Self.F.Error
    comptime Environment = Self.F.Environment
    comptime GraphInvocation = DurableContext[Self.GraphError, Self.Environment]
    var cell: SharedSlot[_BodyCell[Self.F]]
    var scope: SharedScope[Self.GraphError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()

    def graph_scope(self) raises MemoryError -> SharedScope[Self.GraphError]:
        return self.scope.try_clone()

    def prepare_graph(
        self, graph: GraphFutureContext[Self.GraphError, Self.Environment]
    ) raises MemoryError -> Self.GraphInvocation:
        return Self.GraphInvocation._from_graph(graph.try_clone())

    def make(
        ref self, ref environment: Self.Environment, mut native: FutureContext
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, environment, native)._mlir_origin
    ]:
        raise MemoryError(MemoryError.UnsupportedRunContract)

    def make_graph(
        ref self,
        ref invocation: Self.GraphInvocation,
        mut native: FutureContext,
    ) raises MemoryError -> Coroutine[
        Self.Value, origin_of(self, invocation, native)._mlir_origin
    ]:
        comptime if Self.once:
            comptime if conforms_to(Self.F, NativeDurableOnceBodyFactory):
                var factory: Optional[Self.F] = None
                var pointer = self.cell._unsafe_mut_pointer()
                with BlockingScopedLock(Pointer(to=pointer[].gate)):
                    if pointer[].factory:
                        factory = pointer[].factory.take()
                if not factory:
                    return _consumed[Self.F.Value, Self.F.Error]()
                # All adapter admission and invocation pinning precede this
                # claim. The returned coroutine owns the consumed captures.
                return factory.take().make_once(invocation, native)
            else:
                raise MemoryError(MemoryError.UnsupportedRunContract)
        else:
            comptime if conforms_to(Self.F, NativeDurableBodyFactory):
                return (
                    self.cell.value().factory.value().make(invocation, native)
                )
            else:
                raise MemoryError(MemoryError.UnsupportedRunContract)


@fieldwise_init
struct _BodyRun[F: _BodyRoles, once: Bool](Movable, UnsafeAuditedCapture):
    var cell: SharedSlot[_BodyCell[Self.F]]
    var construction: EffectConstruction[Self.F.Error, Self.F.Environment]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()


def _make_body[
    F: _BodyRoles, once: Bool
](
    capture: _BodyRun[F, once],
    scope: SharedScope[F.Error],
    mut environment: F.Environment,
) raises FailureReason[F.Error] -> Effect[F.Value, F.Error, F.Environment]:
    try:
        var native = _DurableFuture[F, once](
            capture.cell.try_clone(), scope.try_clone()
        )
        return Effect[
            F.Value, F.Error, F.Environment
        ].from_exit_future_with_context_with_storage(
            capture.construction, native^
        )
    except error:
        raise FailureReason[F.Error].expected(
            capture.construction.capacity_error(error)
        )


def _from_body[
    F: _BodyRoles, once: Bool
](
    construction: EffectConstruction[F.Error, F.Environment],
    execution: PreparedScopedExecution[F.Error],
    var factory: F,
) -> Durable[F.Value, F.Error, F.Environment]:
    require_owned_capture[F]()
    try:
        var cell = construction.capture(
            _BodyCell[F](BlockingSpinLock(), Optional(factory^))
        )
        var body = _BodyRun[F, once](cell^, construction.try_clone())
        var effect = scoped_with_storage[
            _BodyRun[F, once],
            F.Value,
            F.Error,
            F.Environment,
            _make_body[F, once],
        ](construction, body^, 0, execution.try_clone())
        return Durable[F.Value, F.Error, F.Environment]._from_effect(effect^)
    except error:
        return Durable[F.Value, F.Error, F.Environment]._from_effect(
            .construction_refused(construction, error^)
        )


def from_body[
    F: NativeDurableBodyFactory
](
    construction: EffectConstruction[F.Error, F.Environment],
    execution: PreparedScopedExecution[F.Error],
    var factory: F,
) -> Durable[F.Value, F.Error, F.Environment]:
    return _from_body[F, False](construction, execution, factory^)


def from_body_once[
    F: NativeDurableOnceBodyFactory
](
    construction: EffectConstruction[F.Error, F.Environment],
    execution: PreparedScopedExecution[F.Error],
    var factory: F,
) -> Durable[F.Value, F.Error, F.Environment]:
    return _from_body[F, True](construction, execution, factory^)
