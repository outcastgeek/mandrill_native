"""Pinned native plan bodies reuse the existing invocation-local graph lane."""
from std.builtin._coroutine import Coroutine
from .typed import ClusterOwner
from .entity_plan import EntityPlanContext
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import MemoryError, SharedSlot
from ..runtime.native_context import FutureContext
from ..runtime.graph_future.context import GraphFutureContext
from ..runtime.graph_future.factory import GraphFutureFactory
from ..scope.shared import SharedScope


trait NativeEntityPlanBodyFactory(Deinitable, Movable):
    comptime Value: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Environment: HasMemory & Deinitable

    def make(
        ref self,
        ref context: EntityPlanContext[Self.Error, Self.Environment],
        mut native: FutureContext,
    ) raises MemoryError -> Coroutine[
        Exit[Self.Value, Self.Error],
        origin_of(self, context, native)._mlir_origin,
    ]:
        ...


@fieldwise_init
struct _EntityFuture[F: NativeEntityPlanBodyFactory](
    GraphFutureFactory, UnsafeAuditedCapture
):
    comptime Value = Exit[Self.F.Value, Self.F.Error]
    comptime GraphError = Self.F.Error
    comptime Environment = Self.F.Environment
    comptime GraphInvocation = EntityPlanContext[
        Self.GraphError, Self.Environment
    ]
    var factory: SharedSlot[Self.F]
    var scope: SharedScope[Self.GraphError]
    var owner: ClusterOwner

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()

    def graph_scope(self) raises MemoryError -> SharedScope[Self.GraphError]:
        return self.scope.try_clone()

    def prepare_graph(
        self, graph: GraphFutureContext[Self.GraphError, Self.Environment]
    ) raises MemoryError -> Self.GraphInvocation:
        return Self.GraphInvocation._from_graph(
            graph.try_clone(), self.owner.try_clone()
        )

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
        return self.factory.value().make(invocation, native)


@fieldwise_init
struct _NativePlan[F: NativeEntityPlanBodyFactory](
    Movable,
    UnsafeAuditedCapture,
    def(
        SharedScope[F.Error], ClusterOwner
    ) -> Effect[F.Value, F.Error, F.Environment],
):
    var factory: SharedSlot[Self.F]
    var construction: EffectConstruction[Self.F.Error, Self.F.Environment]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()

    def __call__(
        self, scope: SharedScope[Self.F.Error], owner: ClusterOwner
    ) -> Effect[Self.F.Value, Self.F.Error, Self.F.Environment]:
        try:
            var factory = _EntityFuture[Self.F](
                self.factory.try_clone(), scope.try_clone(), owner.try_clone()
            )
            return Effect[
                Self.F.Value, Self.F.Error, Self.F.Environment
            ].from_exit_future_with_context_with_storage(
                self.construction, factory^
            )
        except error:
            return .construction_refused(self.construction, error^)


def from_body[
    F: NativeEntityPlanBodyFactory
](
    var factory: F, construction: EffectConstruction[F.Error, F.Environment]
) -> EntityResourcePlan[F.Value, F.Error, F.Environment]:
    require_owned_capture[F]()
    comptime Plan = EntityResourcePlan[F.Value, F.Error, F.Environment]
    try:
        var owner = (
            construction.memory().reserve[F]().initialize(factory^).share()
        )
        return Plan.new(
            _NativePlan[F](owner^, construction.try_clone()), construction
        )
    except error:
        return Plan.refused(error^, construction._on_memory)


from .entity_resource import EntityResourcePlan
