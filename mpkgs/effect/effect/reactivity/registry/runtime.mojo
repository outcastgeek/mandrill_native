"""Atom registry owner fences and graph transitions; publication stays outside gates."""
from .identity import AtomId, AtomKind
from .error import AtomRegistryError
from .collections import AtomSet
from .memory import GraphOwner, AtomRegistryMemory
from .snapshots import AtomChanges, AtomDependencies
from ..ordinary_invalidation import InvalidationRegistry, InvalidationError
from ..atom_ref.observations import AtomObservations
from ...memory.storage import PreparedMemory, MemoryError
from ...concurrent.queue import BoundedQueueCapacity
from ...concurrent.pub_sub import PubSubOverflow, PubSubShutdown
from ...core.capture import UnsafeAuditedCapture
from ...core.computation import Effect, EffectConstruction, HasMemory
from ...memory.cleanup import PreparedCleanupConfig


@fieldwise_init
struct AtomRegistry(Movable, UnsafeAuditedCapture):
    var _graph: GraphOwner
    var _invalidations: InvalidationRegistry
    var _recipes: Optional[PreparedMemory]
    var _controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def new(
        buffer: BoundedQueueCapacity,
        overflow: PubSubOverflow,
        controls: PreparedMemory,
    ) raises AtomRegistryError -> Self:
        var invalidations: InvalidationRegistry
        try:
            invalidations = InvalidationRegistry.new(buffer, overflow, controls)
        except error:
            raise AtomRegistryError.from_invalidation(error^)
        return Self.from_invalidations(invalidations^, controls)

    @staticmethod
    def from_invalidations(
        var invalidations: InvalidationRegistry, controls: PreparedMemory
    ) raises AtomRegistryError -> Self:
        try:
            return Self(
                GraphOwner.ordinary(controls),
                invalidations^,
                None,
                controls.try_clone(),
            )
        except error:
            raise AtomRegistryError.from_memory(error)

    @staticmethod
    def new_with_memory(
        var invalidations: InvalidationRegistry, storage: AtomRegistryMemory
    ) raises AtomRegistryError -> Self:
        try:
            return Self(
                storage.checkout(),
                invalidations^,
                storage.recipes.try_clone(),
                storage.recipes.try_clone(),
            )
        except error:
            raise AtomRegistryError.from_memory(error)

    def try_clone(self) raises MemoryError -> Self:
        var recipes: Optional[PreparedMemory] = None
        if self._recipes:
            recipes = self._recipes.value().try_clone()
        return Self(
            self._graph.try_clone(),
            self._invalidations.try_clone(),
            recipes^,
            self._controls.try_clone(),
        )

    def invalidations(self) raises MemoryError -> InvalidationRegistry:
        return self._invalidations.try_clone()

    def same_instance(self, other: Self) -> Bool:
        return self._graph.same_owner(other._graph)

    def register_owned(
        self, id: AtomId, kind: AtomKind
    ) raises AtomRegistryError -> UInt64:
        var gate = self._graph.lock()
        return gate.value().register(id, kind)

    def register(self, id: AtomId, kind: AtomKind) raises AtomRegistryError:
        _ = self.register_owned(id, kind)

    def dependency_version(
        self, id: AtomId, owner: UInt64
    ) raises AtomRegistryError -> UInt64:
        var gate = self._graph.lock()
        var index = gate.value().node_index(id)
        if gate.value().nodes.at_index(index).owner != owner:
            raise AtomRegistryError.stale_owner(id)
        return gate.value().nodes.at_index(index).version

    def _begin(
        self, id: AtomId, owner: Optional[UInt64]
    ) raises AtomRegistryError -> UInt64:
        var gate = self._graph.lock()
        var index = gate.value().node_index(id)
        if owner and gate.value().nodes.at_index(index).owner != owner.value():
            raise AtomRegistryError.stale_owner(id)
        if not gate.value().nodes.at_index(index).kind.is_derived():
            raise AtomRegistryError.not_derived(id)
        if not gate.value().next_generation:
            raise AtomRegistryError.generation_exhausted(id)
        var generation = gate.value().next_generation.value()
        if generation == UInt64.max:
            gate.value().next_generation = None
        else:
            gate.value().next_generation = generation + 1
        gate.value().nodes.at_index(index).generation = generation
        gate.value().nodes.at_index(index).invalidated = False
        return generation

    def begin_evaluation(self, id: AtomId) raises AtomRegistryError -> UInt64:
        return self._begin(id, None)

    def begin_evaluation_owned(
        self, id: AtomId, owner: UInt64
    ) raises AtomRegistryError -> UInt64:
        return self._begin(id, Optional(owner))

    def is_current(self, id: AtomId, generation: UInt64) -> Bool:
        var gate = self._graph.lock()
        var position = gate.value().nodes.find(id)
        return (
            not gate.value().disposed
            and position >= 0
            and not gate.value().nodes.at_index(position).invalidated
            and gate.value().nodes.at_index(position).generation
            == Optional(generation)
        )

    def owns_evaluation(self, id: AtomId, generation: UInt64) -> Bool:
        var gate = self._graph.lock()
        var position = gate.value().nodes.find(id)
        return (
            not gate.value().disposed
            and position >= 0
            and gate.value().nodes.at_index(position).generation
            == Optional(generation)
        )

    def dependencies_of(
        self, id: AtomId
    ) raises AtomRegistryError -> AtomDependencies:
        var owner: GraphOwner
        try:
            owner = self._graph.try_clone()
        except error:
            raise AtomRegistryError.from_memory(error)
        var gate = self._graph.lock()
        var index = gate.value().node_index(id)
        try:
            return AtomDependencies(
                gate.value().nodes.at_index(index).dependencies.try_clone(),
                owner^,
            )
        except error:
            raise AtomRegistryError.from_memory(error)

    def _collect(
        self, dependencies: Span[mut=False, AtomId, _]
    ) raises AtomRegistryError -> AtomSet:
        var proposed: AtomSet
        try:
            var gate = self._graph.lock()
            proposed = gate.value().empty_set()
        except error:
            raise AtomRegistryError.from_memory(error)
        try:
            for index in range(len(dependencies)):
                _ = proposed.insert(dependencies[index].try_clone())
        except error:
            raise AtomRegistryError.from_memory(error)
        return proposed^

    def replace_dependencies(
        self, id: AtomId, dependencies: Span[mut=False, AtomId, _]
    ) raises AtomRegistryError:
        var proposed = self._collect(dependencies)
        var gate = self._graph.lock()
        var index = gate.value().node_index(id)
        if not gate.value().nodes.at_index(index).kind.is_derived():
            raise AtomRegistryError.not_derived(id)
        gate.value().validate_dependencies(id, proposed)
        gate.value().install_dependencies(id, proposed)

    def commit_source(
        self, id: AtomId, owner: UInt64
    ) raises AtomRegistryError -> AtomChanges:
        var gate = self._graph.lock()
        var position = gate.value().node_index(id)
        if gate.value().nodes.at_index(position).owner != owner:
            raise AtomRegistryError.stale_owner(id)
        var version = gate.value().stamp(id)
        var snapshot: GraphOwner
        try:
            snapshot = self._graph.try_clone()
        except error:
            raise AtomRegistryError.from_memory(error)
        var affected = gate.value().walk(id, True)
        gate.value().apply_change(id, version, affected)
        return AtomChanges.retained(affected^, snapshot^)

    def changed_now(self, id: AtomId) raises AtomRegistryError -> AtomChanges:
        var gate = self._graph.lock()
        _ = gate.value().node_index(id)
        var version = gate.value().stamp(id)
        var snapshot: GraphOwner
        try:
            snapshot = self._graph.try_clone()
        except error:
            raise AtomRegistryError.from_memory(error)
        var affected = gate.value().walk(id, True)
        gate.value().apply_change(id, version, affected)
        return AtomChanges.retained(affected^, snapshot^)

    def commit_evaluation(
        self,
        id: AtomId,
        generation: UInt64,
        observed: Optional[AtomObservations],
    ) raises AtomRegistryError -> Tuple[Bool, AtomChanges]:
        var snapshot: GraphOwner
        try:
            snapshot = self._graph.try_clone()
        except error:
            raise AtomRegistryError.from_memory(error)
        var gate = self._graph.lock()
        var position = gate.value().node_index(id)
        if (
            gate.value().nodes.at_index(position).generation
            != Optional(generation)
            or gate.value().nodes.at_index(position).invalidated
        ):
            return False, AtomChanges.empty()
        var current = True
        if observed:
            var values = observed.value().as_span()
            for index in range(len(values)):
                var target = gate.value().nodes.find(values[index].id)
                if (
                    target < 0
                    or gate.value().nodes.at_index(target).version
                    != values[index].version
                ):
                    current = False
        var change_owner: Optional[GraphOwner] = None
        var affected: Optional[AtomSet] = None
        var stamp: UInt64 = 0
        if current:
            stamp = gate.value().stamp(id)
            try:
                change_owner = snapshot.try_clone()
            except error:
                raise AtomRegistryError.from_memory(error)
            affected = gate.value().walk(id, True)
        if observed:
            var proposed: AtomSet
            try:
                proposed = gate.value().empty_set()
                var values = observed.value().as_span()
                for index in range(len(values)):
                    _ = proposed.insert(values[index].id.try_clone())
            except error:
                raise AtomRegistryError.from_memory(error)
            gate.value().validate_dependencies(id, proposed)
            gate.value().install_dependencies(id, proposed)
            if not current:
                gate.value().nodes.at_index(position).invalidated = True
                return False, AtomChanges.retained(proposed^, snapshot^)
        if current:
            gate.value().apply_change(id, stamp, affected.value())
            return True, AtomChanges.retained(
                affected.take(), change_owner.take()
            )
        return False, AtomChanges.empty()

    def remove_now(
        self, id: AtomId, owner: Optional[UInt64] = None
    ) raises AtomRegistryError -> Optional[AtomChanges]:
        var gate = self._graph.lock()
        gate.value().ensure_live()
        var position = gate.value().nodes.find(id)
        if position < 0:
            return None
        if (
            owner
            and gate.value().nodes.at_index(position).owner != owner.value()
        ):
            return None
        var snapshot: GraphOwner
        try:
            snapshot = self._graph.try_clone()
        except error:
            raise AtomRegistryError.from_memory(error)
        var affected = gate.value().walk(id, True)
        var retired = gate.value().nodes.remove(id)
        if not retired:
            raise AtomRegistryError.missing(id)
        for index in range(len(affected)):
            ref dependent = affected.at(index)
            if dependent.equals(id):
                continue
            var target = gate.value().nodes.find(dependent)
            if target >= 0:
                gate.value().nodes.at_index(target).invalidated = True
        for index in range(len(retired.value().dependencies)):
            var target = gate.value().dependents.find(
                retired.value().dependencies.at(index)
            )
            if target >= 0:
                _ = gate.value().dependents.at_index(target).remove(id)
        var reverse = gate.value().dependents.remove(id)
        if reverse:
            for index in range(len(reverse.value())):
                var target = gate.value().nodes.find(reverse.value().at(index))
                if target >= 0:
                    _ = (
                        gate.value()
                        .nodes.at_index(target)
                        .dependencies.remove(id)
                    )
        return AtomChanges.retained(affected^, snapshot^)

    def dispose_now(self) -> Bool:
        var gate = self._graph.lock()
        if gate.value().disposed:
            return False
        gate.value().disposed = True
        gate.value().nodes.clear()
        gate.value().dependents.clear()
        return True

    def notify[
        R: HasMemory
    ](self, var keys: AtomChanges) -> Effect[NoneType, AtomRegistryError, R]:
        from .actions import notify

        return notify[R](self, keys^)

    def notify_with_storage[
        E: Movable & Deinitable,
        R: HasMemory,
        map_error: def(var AtomRegistryError) thin -> E,
    ](
        self,
        var keys: AtomChanges,
        construction: EffectConstruction[E, R],
        cleanup: PreparedCleanupConfig[E],
    ) -> Effect[NoneType, E, R]:
        from .actions import notify_with_storage

        return notify_with_storage[E, R, map_error](
            self, keys^, construction, cleanup
        )

    def changed[
        R: HasMemory
    ](self, var id: AtomId) -> Effect[NoneType, AtomRegistryError, R]:
        from .actions import changed

        return changed[R](self, id^)

    def remove[
        R: HasMemory
    ](self, var id: AtomId) -> Effect[Bool, AtomRegistryError, R]:
        from .actions import remove

        return remove[R](self, id^, None)

    def remove_owned[
        R: HasMemory
    ](self, var id: AtomId, owner: Optional[UInt64]) -> Effect[
        Bool, AtomRegistryError, R
    ]:
        from .actions import remove

        return remove[R](self, id^, owner)

    def dispose[
        R: HasMemory
    ](self, mode: PubSubShutdown) -> Effect[Bool, AtomRegistryError, R]:
        from .actions import dispose

        return dispose[R](self, mode)
