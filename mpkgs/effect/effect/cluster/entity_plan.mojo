"""Native activation plans bind through the existing invocation's graph lane."""
from std.builtin.rebind import rebind, rebind_var
from .typed import ClusterOwner
from .entity_resource import EntityResourcePlan
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import PrimaryOutcome, FailureReason
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import MemoryError
from ..runtime.graph_future.context import GraphFutureContext
from ..runtime.graph_future.binding import Binding
from ..runtime.poll import PendingOperation
from ..scope.shared import SharedScope
from ..scope.resource import ResourceBinding
from ..scope.owner import ResourceValue


trait EntityPlanBindable(Deinitable, Movable):
    """Roles shared by the canonical Effect, resource and nested-plan adapters.

    EntityPlanContext.bind accepts those concrete description families only;
    implementing this role cannot install another evaluator in the context.
    """

    comptime Value: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Environment: HasMemory


__extension Effect(EntityPlanBindable):
    def in_activation(
        deinit self,
        scope: SharedScope[Self.E],
        owner: ClusterOwner,
        construction: EffectConstruction[Self.E, Self.R],
    ) -> Self:
        return self^


__extension EntityResourcePlan(EntityPlanBindable):
    def in_activation(
        deinit self,
        scope: SharedScope[Self.E],
        owner: ClusterOwner,
        construction: EffectConstruction[Self.E, Self.R],
    ) -> Effect[Self.A, Self.E, Self.R]:
        return self.acquire(scope, owner)


__extension ResourceBinding(EntityPlanBindable):
    def in_activation(
        deinit self,
        scope: SharedScope[Self.E],
        owner: ClusterOwner,
        construction: EffectConstruction[Self.E, Self.R],
    ) -> Effect[ResourceValue[Self.T], Self.E, Self.R]:
        return self.acquire_scoped_with_storage(construction, scope)


@fieldwise_init
struct EntityPlanContext[E: Movable & Deinitable, R: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var graph: GraphFutureContext[Self.E, Self.R]
    var _owner: ClusterOwner

    @staticmethod
    def audit_capture():
        require_owned_capture[GraphFutureContext[Self.E, Self.R]]()
        require_owned_capture[ClusterOwner]()

    @staticmethod
    def _from_graph(
        var graph: GraphFutureContext[Self.E, Self.R], var owner: ClusterOwner
    ) -> Self:
        return Self(graph^, owner^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.graph.try_clone(), self._owner.try_clone())

    def owner(self) -> ref[self._owner] ClusterOwner:
        return self._owner

    def scope(self) raises MemoryError -> SharedScope[Self.E]:
        return self.graph.scope()

    def cooperate(ref self) -> Binding[NoneType, Self.E, Self.R]:
        return self.graph.cooperate()

    def bind[
        A: Movable & Deinitable
    ](ref self, var program: Effect[A, Self.E, Self.R]) -> Binding[
        A, Self.E, Self.R
    ]:
        try:
            var scope = self.graph.scope()
            var owner = self._owner.try_clone()
            return self.graph.bind(program^)
        except error:
            return Binding[A, Self.E, Self.R].refused(
                error^, self.graph.construction._on_memory
            )

    def bind[
        A: Movable & Deinitable
    ](ref self, var program: EntityResourcePlan[A, Self.E, Self.R]) -> Binding[
        A, Self.E, Self.R
    ]:
        try:
            var scope = self.graph.scope()
            var owner = self._owner.try_clone()
            var converted = program.acquire(scope, owner)
            return self.graph.bind(converted^)
        except error:
            return Binding[A, Self.E, Self.R].refused(
                error^, self.graph.construction._on_memory
            )

    def bind[
        C: Movable & Deinitable,
        T: Movable & Deinitable,
        Release: PendingOperation,
        release: def(
            C, var T, PrimaryOutcome[Self.E]
        ) thin raises FailureReason[Self.E] -> Release,
    ](
        ref self,
        var program: ResourceBinding[C, T, Self.E, Self.R, Release, release],
    ) -> Binding[ResourceValue[T], Self.E, Self.R]:
        try:
            var scope = self.graph.scope()
            var owner = self._owner.try_clone()
            var converted = program.acquire_scoped_with_storage(
                self.graph.construction, scope
            )
            comptime Converted = type_of(converted)
            comptime assert Converted.A == ResourceValue[T]
            comptime assert Converted.E == Self.E
            comptime assert Converted.R == Self.R
            return self.graph.bind(
                rebind_var[Effect[ResourceValue[T], Self.E, Self.R]](converted^)
            )
        except error:
            return Binding[ResourceValue[T], Self.E, Self.R].refused(
                error^, self.graph.construction._on_memory
            )
